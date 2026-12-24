import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/playback_entry_snapshot.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/media_session.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

const _old = Episode(id: 'old', title: '第2集', flag: 'A');
const _next = Episode(id: 'third', title: '第3集', flag: 'A');
const _fresh = Episode(id: 'fresh', title: 'EP02', flag: 'A');
const _other = Episode(id: 'other', title: '第2集', flag: 'B');
const _url = 'https://media.invalid/fresh.m3u8';
const _playable = [StreamCandidate(url: _url, kind: 'hls')];
SourinCoreException _expired() =>
    SourinCoreException('所选剧集未由当前来源签发，请刷新详情', 'unsupported');

Map<String, dynamic> _detail(
  List<Episode> episodes, {
  String id = 'fixture:show',
}) => {
  'id': id,
  'title': '剧集',
  'episodes': [
    for (final e in episodes) {'id': e.id, 'title': e.title, 'flag': e.flag},
  ],
};

Future<MediaSession> _mount(
  WidgetTester t, {
  List<Episode> episodes = const [_old, _next],
  bool unlisted = false,
  String? workYear,
  void Function(PlaybackEntrySnapshot, String?)? onSourceChanged,
}) async {
  await t.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(
    MaterialApp(
      home: PlayerPage(
        provider: 'fixture',
        id: 'show',
        title: '剧集',
        workYear: workYear,
        episodeId: episodes.first.id,
        episodeTitle: episodes.first.title,
        episodeIndex: 0,
        episodes: unlisted ? const [] : episodes,
        sourceCode: episodes.first.flag,
        onSourceChanged: onSourceChanged,
      ),
    ),
  );
  await t.pump();
  return t.state(find.byType(PlayerPage)) as MediaSession;
}

// Flutter 在执行 addTearDown 前就会检查遗留计时器。先退场，再让已取消的
// 续播轮询及换源提示在测试时钟内结束，不等待真实时间。
void _playerTest(String description, WidgetTesterCallback body) {
  testWidgets(description, (tester) async {
    try {
      await body(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    }
  });
}

void main() {
  late List<Map<String, dynamic>> details;
  late List<PlayRequest> requests;
  Progress? progress;
  late Future<Map<String, dynamic>> Function() refresh;
  late Future<List<StreamCandidate>> Function(PlayRequest) resolve;

  setUp(() {
    details = [];
    requests = [];
    progress = null;
    refresh = () async => _detail([_other, _next, _fresh]);
    resolve = (request) async {
      if (request.episodeId == _old.id) throw _expired();
      return _playable;
    };
    RemoteBridge.instance.stop();
    UiPrefs.debugResetForTest();
    debugPlayerSkipOpenForProbe = true;
    PlaybackDiskCache.debugTransport = (_, _) async => null;
    SourinApi.debugSkipMarkerFetcher = (_, _) async => null;
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'get_progress') return progress?.toJson();
      if (command == 'get_detail') {
        details.add(args!);
        return refresh();
      }
      return null;
    };
    SourinApi.debugResolveStreamFetcher = (_, _, {PlayRequest? req}) async {
      requests.add(req!);
      return resolve(req);
    };
  });
  tearDown(() {
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = false;
    PlaybackDiskCache.debugTransport = null;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    UiPrefs.debugResetForTest();
  });

  _playerTest('起播强制获取同源详情，按原线路唯一集号重新取流并采用新目录', (t) async {
    final session = await _mount(t);
    expect(details.single, containsPair('force_refresh', true));
    expect(details.single, containsPair('with_health_lease', true));
    expect(details.single, containsPair('provider', 'fixture'));
    expect(details.single, containsPair('id', 'show'));
    expect(requests.map((r) => r.episodeId), ['old', 'fresh']);
    final retry = requests.last;
    expect(retry.flag, 'A');
    expect(retry.sourceCode, 'A');
    expect(retry.episodeOrder, 2);
    expect(retry.episodeTitle, _fresh.title);
    expect(session.currentEpisodeId, 'fresh');
    expect(debugPlayerEpisodeIndexForProbe(), 2);
    expect(debugPlayerStreamUrlsForProbe(), [_url]);
    expect(debugPlayerStartPlaybackCallsForProbe(), 1);
    session.updateEpisodes([_old, _next]);
    expect(session.currentEpisodeId, 'fresh');
    expect(debugPlayerEpisodeIndexForProbe(), 2);
    expect(await debugPlayerReloadForProbe(), isTrue);
    expect(requests.last.episodeId, 'fresh');
    expect(details, hasLength(1));
  });

  _playerTest('真实取流命令收到过期错误后绕过旧详情，再以新标识取流', (t) async {
    SourinApi.debugResolveStreamFetcher = null;
    final ids = <String>[];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'get_detail') {
        return _detail(args?['force_refresh'] == true ? [_fresh] : [_old]);
      }
      if (command != 'resolve_stream') return null;
      final request = args!['req'] as Map<String, dynamic>;
      final id = request['episode_id'] as String;
      ids.add(id);
      if (id == 'old') {
        return {
          '_sourin_health': 1,
          'kind': 'unsupported',
          'error': 'unsupported: 所选剧集已过期或来源变化，请刷新详情',
        };
      }
      return [
        if (id == 'fresh' && request['flag'] == 'A')
          {'url': _url, 'kind': 'hls'},
      ];
    };
    final session = await _mount(t);
    expect(ids, ['old', 'fresh']);
    expect(session.currentEpisodeId, 'fresh');
    expect(debugPlayerStreamUrlsForProbe(), [_url]);
    expect(debugPlayerStartPlaybackCallsForProbe(), 1);
  });

  _playerTest('重签前的同集历史仍可续播，初次取流未持有目录也不换集', (t) async {
    progress = const Progress(
      key: 'saved',
      provider: 'fixture',
      nativeId: 'show',
      title: '剧集',
      episodeId: 'old',
      episodeTitle: '第2集',
      position: 36,
      duration: 95,
    );
    final session = await _mount(t, unlisted: true);
    expect(session.currentEpisodeId, 'fresh');
    expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 36));
    expect(requests.last.episodeOrder, 2);
  });

  _playerTest('原线消失、异集、跨季、重号或复用标识不重试，不改变原集', (t) async {
    const conflicts = [
      [_other],
      [_old],
      [_next, _other],
      [Episode(id: 'x', title: 'S02E02', flag: 'A')],
      [Episode(id: 'x', title: '第2集上', flag: 'A')],
      [Episode(id: 'x', title: '第2集', flag: 'A'), _fresh],
      [Episode(id: 'fresh', title: '第3集', flag: 'A'), _fresh],
      [Episode(id: 'fresh', title: '第3集', flag: 'B'), _fresh],
      [Episode(id: 'old', title: '第3集', flag: 'A'), _fresh],
      [Episode(id: ' ', title: '第2集', flag: 'A')],
    ];
    refresh = () async => _detail(conflicts.first);
    final session = await _mount(t);
    for (final item in conflicts.indexed) {
      if (item.$1 != 0) {
        refresh = () async => _detail(item.$2);
        await debugPlayerReloadForProbe();
      }
      expect(session.currentEpisodeId, 'old');
      expect(debugPlayerEpisodeIndexForProbe(), 0);
      expect(requests.last.episodeId, 'old');
      expect(requests, hasLength(item.$1 + 1));
      expect(debugPlayerStartPlaybackCallsForProbe(), 0);
    }
    refresh = () async => _detail([_fresh], id: 'fixture:another');
    await debugPlayerReloadForProbe();
    expect(requests.last.episodeId, 'old');
    expect(session.currentEpisodeId, 'old');
  });

  _playerTest('仅签发错误强刷一次，失败、空列表和不可播候选都不替换现有目录或候选', (t) async {
    resolve = (_) async => _playable;
    final session = await _mount(t);
    expect(debugPlayerStreamUrlsForProbe(), [_url]);
    for (final error in [
      SourinCoreException('所选剧集已过期', 'network'),
      SourinCoreException('此格式不支持', 'unsupported'),
    ]) {
      resolve = (_) async => throw error;
      await debugPlayerReloadForProbe();
      expect(details, isEmpty);
      expect(debugPlayerErrorForProbe(), error.toString());
    }
    for (final outcome in [
      () async => throw _expired(),
      () async => <StreamCandidate>[],
      () async => const [StreamCandidate(url: _url, drmProtected: true)],
    ]) {
      final count = details.length;
      requests.clear();
      resolve = (r) async {
        if (r.episodeId == 'old') throw _expired();
        return outcome();
      };
      await debugPlayerReloadForProbe();
      expect(details, hasLength(count + 1));
      expect(requests.map((r) => r.episodeId), ['old', 'fresh']);
      expect(session.currentEpisodeId, 'old');
      expect(debugPlayerEpisodeIndexForProbe(), 0);
      expect(debugPlayerStreamUrlsForProbe(), [_url]);
      expect(debugPlayerErrorForProbe(), isNotNull);
      expect(debugPlayerStartPlaybackCallsForProbe(), 1);
    }
  });

  _playerTest('详情刷新失败后不覆盖已选剧集或已有候选，不再取流', (t) async {
    resolve = (_) async => _playable;
    final session = await _mount(t);
    requests.clear();
    resolve = (_) async => throw _expired();
    final failure = SourinCoreException('暂时无法获取详情', 'network');
    refresh = () async => throw failure;
    await debugPlayerReloadForProbe();
    expect(requests.single.episodeId, 'old');
    expect(details.single, containsPair('force_refresh', true));
    expect(session.currentEpisodeId, 'old');
    expect(debugPlayerStreamUrlsForProbe(), [_url]);
    expect(debugPlayerErrorForProbe(), failure.toString());
    expect(debugPlayerStartPlaybackCallsForProbe(), 1);
  });

  _playerTest('同一播放会话多次刷新，旧请求迟到的异常不会覆盖已采用的新目录', (t) async {
    const latest = Episode(id: 'latest', title: '第2集', flag: 'A');
    final late = Completer<List<StreamCandidate>>();
    resolve = (r) async {
      if (r.episodeId == 'old') throw _expired();
      if (r.episodeId == 'fresh') return late.future;
      return _playable;
    };
    final session = await _mount(t);
    expect(requests.last.episodeId, 'fresh');
    expect(session.currentEpisodeId, 'old');
    refresh = () async => _detail([latest]);
    expect(await debugPlayerReloadForProbe(), isTrue);
    expect(session.currentEpisodeId, 'latest');
    late.completeError(_expired());
    await t.pump();
    expect(session.currentEpisodeId, 'latest');
    expect(requests.map((r) => r.episodeId), ['old', 'fresh', 'old', 'latest']);
    expect(details, hasLength(2));
    expect(debugPlayerStreamUrlsForProbe(), [_url]);
    expect(debugPlayerStartPlaybackCallsForProbe(), 1);
    expect(debugPlayerErrorForProbe(), isNull);
  });

  for (final waitForDetail in [true, false]) {
    _playerTest('切集后旧${waitForDetail ? "详情" : "重签取流"}即使更晚完成也不会覆盖新结果', (
      t,
    ) async {
      final gate = Completer<void>();
      refresh = () async {
        if (waitForDetail) await gate.future;
        return _detail([_fresh]);
      };
      resolve = (r) async {
        if (r.episodeId == 'old') throw _expired();
        if (r.episodeId == 'fresh') {
          await gate.future;
          return const [
            StreamCandidate(url: 'https://media.invalid/late.m3u8'),
          ];
        }
        return _playable;
      };
      final session = await _mount(t);
      expect(details, hasLength(1));
      expect(requests.last.episodeId, waitForDetail ? 'old' : 'fresh');
      expect(await debugPlayerGotoEpisodeForProbe(_next), isTrue);
      expect(session.currentEpisodeId, 'third');
      expect(debugPlayerStreamUrlsForProbe(), [_url]);
      gate.complete();
      await t.pump();
      expect(session.currentEpisodeId, 'third');
      expect(debugPlayerStreamUrlsForProbe(), [_url]);
      expect(requests.last.episodeId, 'third');
      expect(debugPlayerStartPlaybackCallsForProbe(), 1);
      expect(debugPlayerErrorForProbe(), isNull);
    });
  }

  _playerTest('目标详情版本冲突或缺少当前集时不取流、不迁移记录', (t) async {
    resolve = (_) async => _playable;
    final adopted = <String>[];
    final session = await _mount(t, workYear: '2022',
        onSourceChanged: (s, _) => adopted.add(s.id));
    final before = requests.length;
    for (final detail in const [
      MediaDetail(id: 'alt', title: '剧集', year: '2023', episodes: [_old]),
      MediaDetail(id: 'alt', title: '剧集剧情揭秘', episodes: [_old]),
      MediaDetail(id: 'alt', title: '剧集 第二季', episodes: [_old]),
      MediaDetail(id: 'alt', title: '剧集', episodes: [_next]),
    ]) {
      await debugPlayerApplySwitchForProbe(provider: 'other', id: 'alt', detail: detail);
      await t.pump();
      expect(requests, hasLength(before));
      expect(adopted, isEmpty);
      expect(debugPlayerSessionKeyForProbe(), 'fixture:show');
      expect(session.currentEpisodeId, 'old');
    }
  });

  _playerTest('更新签发标识时拒绝同一内容 ID 的跨年详情', (t) async {
    refresh = () async => {..._detail([_fresh]), 'year': '2023'};
    final session = await _mount(t, workYear: '2022');
    expect(details, hasLength(1));
    expect(requests.single.episodeId, 'old');
    expect(session.currentEpisodeId, 'old');
  });

  _playerTest('换源只在重签可播后同时更新播放器和详情快照', (t) async {
    final adopted = <(PlaybackEntrySnapshot, String?)>[];
    resolve = (_) async => _playable;
    final session = await _mount(
      t,
      onSourceChanged: (snapshot, id) => adopted.add((snapshot, id)),
    );
    const pending = MediaDetail(
      id: 'other:work',
      title: '剧集 [1080P]',
      episodes: [_old],
    );
    refresh = () async => _detail([_next, _fresh, _other], id: pending.id);
    Future<bool> change() => debugPlayerApplySwitchForProbe(
      provider: 'other',
      id: 'work',
      detail: pending,
    );
    resolve = (r) async {
      if (r.episodeId == 'old') throw _expired();
      return [];
    };
    await change();
    expect(adopted, isEmpty);
    expect(debugPlayerSessionKeyForProbe(), 'fixture:show');
    expect(session.currentEpisodeId, 'old');
    expect(debugPlayerStreamUrlsForProbe(), [_url]);
    resolve = (r) async {
      if (r.episodeId == 'old') throw _expired();
      return _playable;
    };
    await change();
    expect(details.last, containsPair('provider', 'other'));
    expect(details.last, containsPair('id', 'work'));
    expect(details.last, containsPair('force_refresh', true));
    expect(debugPlayerSessionKeyForProbe(), 'other:work');
    expect(session.currentEpisodeId, 'fresh');
    expect(debugPlayerEpisodeIndexForProbe(), 1);
    expect(adopted.single.$2, 'fresh');
    expect(adopted.single.$1.detail.episodes.map((e) => e.id), [
      'third',
      'fresh',
      'other',
    ]);
    expect(adopted.single.$1.catalogue!.map((e) => e.id), ['third', 'fresh']);
  });
}

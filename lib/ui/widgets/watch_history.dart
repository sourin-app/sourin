import 'package:flutter/foundation.dart';

import '../../core/progress_backfill.dart';
import '../../core/progress_origin.dart';
import '../../core/sourin_api.dart';

typedef WatchHistory = ({List<Progress> rows, int count});
typedef WatchHistoryLoad = ({WatchHistory? preview, List<Progress>? progress});

String? historyEpisodeTitle(Progress progress) {
  final title = progress.episodeTitle;
  if (progress.provider != kProgressLocalProvider) return title;
  final file = progress.nativeId.replaceAll('\\', '/').split('/').last;
  final id = progress.episodeId;
  if (!isVideoFileName(file) || (id != null && id.isNotEmpty && id != file)) {
    return title;
  }
  final base = file.substring(0, file.lastIndexOf('.'));
  if (title != null && title.isNotEmpty && title != base && title != file) {
    return title;
  }
  final normalized = normalizeDownloadedEpisodeTitle(base);
  return normalized == base ? title : normalized;
}

String historyRemaining(Progress p) {
  if (p.finished) return '已看完';
  if (p.duration <= 0) return '时长未知';
  final left = p.duration - p.position.clamp(0, p.duration);
  if (left == 0) return '已看完';
  if (left < 60) return '剩 $left 秒';
  final m = left ~/ 60;
  if (m < 60) return '剩 $m 分钟';
  if (m % 60 == 0) return '剩 ${m ~/ 60} 小时';
  return '剩 ${m ~/ 60} 小时 ${m % 60} 分';
}

Future<WatchHistoryLoad> loadWatchHistory({
  required int limit,
  required String logTag,
}) async {
  final (history, progress) = await (
    SourinApi.listHistory(limit: limit).then<List<HistoryEntry>?>((v) => v).catchError((e) {
      debugPrint('[$logTag] 取历史失败（保留旧数据）: $e');
      return null;
    }),
    SourinApi.listAllProgress().then<List<Progress>?>((v) => v).catchError((e) {
      debugPrint('[$logTag-REM] 取进度失败（保留旧数据）: $e');
      return null;
    }),
  ).wait;
  final preview = history == null || progress == null
      ? null
      : watchHistoryPreview(history: history, progress: progress, limit: limit);
  return (preview: preview, progress: progress);
}

// 两个查询均按时间降序返回。分集进度还包含跨设备同步的记录和原集 ID。
WatchHistory watchHistoryPreview({
  required List<HistoryEntry> history,
  required List<Progress> progress,
  required int limit,
}) {
  final latest = <(String, String), Progress>{};
  final localEpisodes = <String, Progress?>{};
  for (final p in progress) {
    latest.putIfAbsent((p.provider, p.nativeId), () => p);
    if (p.provider == kProgressLocalProvider && (p.episodeId?.isNotEmpty ?? false)) {
      localEpisodes.update(p.nativeId, (_) => null, ifAbsent: () => p);
    }
  }
  final candidates = <(String, String)>{...latest.keys.take(limit)};
  for (final entry in history) {
    final key = (entry.provider, entry.nativeId);
    candidates.add(key);
    final p = latest[key];
    if (p != null && p.updatedAt >= entry.watchedAt) {
      if (p.updatedAt == entry.watchedAt && entry.cover != null) {
        latest[key] = withBackfilledMeta(p, title: p.title, cover: entry.cover);
      }
      continue;
    }
    latest[key] = Progress(
      key: entry.key,
      provider: entry.provider,
      nativeId: entry.nativeId,
      title: entry.title,
      cover: entry.cover,
      episodeTitle: entry.episodeTitle,
      position: entry.position,
      duration: entry.duration,
      finished: entry.duration > 0 && entry.position * 100 >= entry.duration * 95,
      updatedAt: entry.watchedAt,
    );
  }
  final rows = [
    for (final key in candidates)
      if (key.$1 == kProgressLocalProvider)
        _restoreLocalEpisode(latest[key]!, localEpisodes[key.$2])
      else
        latest[key]!,
  ];
  rows.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  return (rows: rows.take(limit).toList(), count: latest.length);
}

Progress _restoreLocalEpisode(Progress latest, Progress? original) {
  if (original == null || (latest.episodeId?.isNotEmpty ?? false)) return latest;
  final path = latest.nativeId.replaceAll('\\', '/');
  if (!path.startsWith('/') && !RegExp(r'^[A-Za-z]:/').hasMatch(path)) return latest;
  final file = path.split('/').last;
  if (original.episodeId != file || !isVideoFileName(file)) return latest;
  return Progress(
    key: original.key,
    provider: latest.provider,
    nativeId: latest.nativeId,
    title: latest.title.trim().isEmpty ? original.title : latest.title,
    cover: (latest.cover?.trim().isNotEmpty ?? false) ? latest.cover : original.cover,
    episodeId: original.episodeId,
    episodeTitle: (latest.episodeTitle?.trim().isNotEmpty ?? false)
        ? latest.episodeTitle : original.episodeTitle,
    position: latest.position,
    duration: latest.duration,
    finished: latest.finished,
    updatedAt: latest.updatedAt,
  );
}

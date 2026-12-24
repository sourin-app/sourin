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

final RegExp _kTrailingBracketYearOrQuality = RegExp(
  r'(?:\s*[(\[（【](?:(?:19|20)\d{2}|4k|2k|2160p|1080p|720p|480p|uhd|hdr|hd|bd|蓝光(?:版)?|超清(?:版)?|高清(?:版)?|标清|国语(?:版)?|粤语(?:版)?|原声(?:版)?|中字|中文字幕|双语|未删减(?:版)?|无删减(?:版)?|完整版|修复版)[)\]）】])+$',
  caseSensitive: false,
);

final RegExp _kTrailingQualityOrYearToken = RegExp(
  r'(?:[\s\-_.·]+(?:(?:19|20)\d{2}|4k|2k|2160p|1080p|720p|480p|uhd|hdr|bluray|blu-?ray|remux|web-?dl|hd|bd|蓝光(?:版)?|超清(?:版)?|高清(?:版)?|标清|国语(?:版)?|粤语(?:版)?|原声(?:版)?|中字|中文字幕|双语|未删减(?:版)?|无删减(?:版)?|完整版|修复版))+$',
  caseSensitive: false,
);

/// 将全角 ASCII 字符折叠为半角，便于同名不同源作品归一化匹配。
String _foldFullWidthAscii(String input) {
  final buf = StringBuffer();
  for (final unit in input.codeUnits) {
    if (unit == 0x3000) {
      buf.writeCharCode(0x20);
    } else if (unit >= 0xFF01 && unit <= 0xFF5E) {
      buf.writeCharCode(unit - 0xFEE0);
    } else {
      buf.writeCharCode(unit);
    }
  }
  return buf.toString();
}

/// 归一化作品名：去除首尾空白、统一全半角与大小写、剥离尾部年份/画质标签。
/// 无有效标题或裸视频文件名无法归类时返回 null（调用方退回 `(provider, nativeId)`）。
String? normalizeHistoryWorkTitle(String title) {
  final raw = _foldFullWidthAscii(title).trim();
  if (raw.isEmpty || isVideoFileName(raw)) return null;
  var cleaned = raw;
  while (true) {
    final next = cleaned
        .replaceFirst(_kTrailingBracketYearOrQuality, '')
        .replaceFirst(_kTrailingQualityOrYearToken, '')
        .trim();
    if (next == cleaned || next.isEmpty) break;
    cleaned = next;
  }
  final key = cleaned.replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
  return key.isEmpty ? null : key;
}

// 两个查询均按时间降序返回。分集进度还包含跨设备同步的记录和原集 ID。
// 在线历史按规范化作品名合并不同源的重复作品，保留最新记录并回填封面与集名；
// 本地记录（provider == 'local'）或无有效标题记录退回 (provider, nativeId) 不误合并。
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
  for (final entry in history) {
    final key = (entry.provider, entry.nativeId);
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
  final resolved = <Progress>[
    for (final entry in latest.entries)
      if (entry.key.$1 == kProgressLocalProvider)
        _restoreLocalEpisode(entry.value, localEpisodes[entry.key.$2])
      else
        entry.value,
  ];
  resolved.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

  final merged = <Object, Progress>{};
  for (final item in resolved) {
    final groupKey = _historyMergeKey(item);
    final existing = merged[groupKey];
    if (existing == null) {
      merged[groupKey] = item;
    } else {
      merged[groupKey] = _mergeHistoryDuplicate(existing, item);
    }
  }
  final rows = merged.values.toList();
  return (rows: rows.take(limit).toList(), count: merged.length);
}

Object _historyMergeKey(Progress item) {
  if (item.provider == kProgressLocalProvider) {
    return (item.provider, item.nativeId);
  }
  final normalized = normalizeHistoryWorkTitle(item.title);
  if (normalized == null) {
    return (item.provider, item.nativeId);
  }
  return ('work', normalized);
}

Progress _mergeHistoryDuplicate(Progress primary, Progress secondary) {
  final hasPrimaryCover = primary.cover?.trim().isNotEmpty ?? false;
  final hasSecondaryCover = secondary.cover?.trim().isNotEmpty ?? false;
  final hasPrimaryEpisode = primary.episodeTitle?.trim().isNotEmpty ?? false;
  final hasSecondaryEpisode = secondary.episodeTitle?.trim().isNotEmpty ?? false;

  final nextCover = hasPrimaryCover
      ? primary.cover
      : (hasSecondaryCover ? secondary.cover : primary.cover);
  final nextEpisodeTitle = hasPrimaryEpisode
      ? primary.episodeTitle
      : (hasSecondaryEpisode ? secondary.episodeTitle : primary.episodeTitle);

  if (nextCover == primary.cover && nextEpisodeTitle == primary.episodeTitle) {
    return primary;
  }
  return Progress(
    key: primary.key,
    provider: primary.provider,
    nativeId: primary.nativeId,
    title: primary.title,
    cover: nextCover,
    episodeId: primary.episodeId,
    episodeTitle: nextEpisodeTitle,
    position: primary.position,
    duration: primary.duration,
    finished: primary.finished,
    updatedAt: primary.updatedAt,
  );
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

/// 统一格式化观看进度副标题（与历史卡片一致）：
/// - 有有效集名且未与卡片标题重复时：`第01集 · 剩 42 分钟` / `第4集 · 已看完`
/// - 否则仅显示剩余时长：`剩 42 分钟` / `已看完`
String watchProgressSubtitle(Progress p, {String? titleUsed}) {
  final et = historyEpisodeTitle(p)?.trim();
  final remaining = historyRemaining(p);
  if (et == null || et.isEmpty || (titleUsed != null && titleUsed.trim() == et)) {
    return remaining;
  }
  return '$et · $remaining';
}

/// 为每条追更/收藏记录匹配最新观看进度（首页「我的」与独立追更页共用）：
/// 1. 优先精确匹配 `(provider, nativeId)`，取最新 `updatedAt`；
/// 2. 在线作品未命中精确源时，按 `normalizeHistoryWorkTitle` 跨源同名兜底；
/// 3. `allProgress` 为空时自动回退至 `fallbackHistory`。
Map<String, Progress> latestProgressByFavoriteKey({
  required Iterable<Favorite> favorites,
  required Iterable<Progress> allProgress,
  Iterable<Progress> fallbackHistory = const <Progress>[],
}) {
  final byWork = <(String, String), Progress>{};
  final byTitle = <String, Progress>{};

  void ingest(Iterable<Progress> source) {
    for (final p in source) {
      final workKey = (p.provider, p.nativeId);
      final existingWork = byWork[workKey];
      if (existingWork == null || p.updatedAt > existingWork.updatedAt) {
        byWork[workKey] = p;
      }
      if (p.provider != kProgressLocalProvider) {
        final normTitle = normalizeHistoryWorkTitle(p.title);
        if (normTitle != null) {
          final existingTitle = byTitle[normTitle];
          if (existingTitle == null || p.updatedAt > existingTitle.updatedAt) {
            byTitle[normTitle] = p;
          }
        }
      }
    }
  }

  ingest(fallbackHistory);
  ingest(allProgress);

  final out = <String, Progress>{};
  for (final f in favorites) {
    Progress? matched = byWork[(f.provider, f.nativeId)];
    if (matched == null && f.provider != kProgressLocalProvider) {
      final normTitle = normalizeHistoryWorkTitle(f.title);
      if (normTitle != null) {
        matched = byTitle[normTitle];
      }
    }
    if (matched != null) {
      out[f.key] = matched;
    }
  }
  return out;
}

/// 追更/收藏卡片副标题：有观看记录时与历史卡片统一，否则使用原兜底副标题。
String? favoriteProgressSubtitle(
  Favorite favorite, {
  Progress? progress,
  String? fallbackSubtitle,
}) {
  if (progress != null) {
    return watchProgressSubtitle(progress, titleUsed: favorite.title);
  }
  return fallbackSubtitle;
}

/// 按渲染相关字段比较两份 `key -> Progress` 映射是否等价，避免无谓重建。
bool sameProgressMap(Map<String, Progress> a, Map<String, Progress> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    final other = b[entry.key];
    if (other == null) return false;
    final p = entry.value;
    if (p.key != other.key ||
        p.episodeTitle != other.episodeTitle ||
        p.percent != other.percent ||
        p.finished != other.finished ||
        historyRemaining(p) != historyRemaining(other)) {
      return false;
    }
  }
  return true;
}


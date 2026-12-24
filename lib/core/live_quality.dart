import '../ui/live_availability.dart';
import 'models.dart';

/// Resolved user-facing quality entry for a playable live stream candidate.
class LiveQualityEntry {
  const LiveQualityEntry({
    required this.stream,
    required this.label,
  });

  final StreamCandidate stream;
  final String label;
}

/// Maps raw live stream labels/qualities/bitrates (e.g. `hls-AL（8000kbps）`,
/// `蓝光8M · 8000kbps · hls-AL`, `FLV`, `HLS`, `M3U8`) to human-readable
/// resolution/quality tiers without exposing CDN or protocol abbreviations.
String formatLiveQualityLabel(StreamCandidate stream) {
  if (isAudioOnlyLine(stream)) return '音频';

  final rawParts = <String>[
    if ((stream.quality ?? '').trim().isNotEmpty) stream.quality!.trim(),
    if ((stream.label ?? '').trim().isNotEmpty) stream.label!.trim(),
  ];
  final raw = rawParts.isEmpty ? stream.displayName.trim() : rawParts.join(' ');
  final lower = raw.toLowerCase();

  if (raw.contains('纯音频') || raw.contains('仅音频') || raw.contains('音频')) {
    return '音频';
  }

  final bitrateKbps = _parseLiveBitrateKbps(lower);

  if (RegExp(r'\b4k\b|2160p?|uhd|超高清', caseSensitive: false).hasMatch(raw)) {
    return '4K';
  }
  if (RegExp(r'\b2k\b|1440p?|qhd', caseSensitive: false).hasMatch(raw)) {
    return '2K';
  }
  if (raw.contains('原画') ||
      raw.contains('臻彩') ||
      RegExp(r'蓝光\s*(?:8|10|12|16|20)\s*m', caseSensitive: false)
          .hasMatch(raw)) {
    return '1080P 原画';
  }
  if (RegExp(r'1080p?|\bfhd\b|全高清', caseSensitive: false).hasMatch(raw)) {
    if (bitrateKbps != null && bitrateKbps >= 6000) return '1080P 原画';
    return '1080P';
  }
  if (raw.contains('蓝光')) {
    if (bitrateKbps != null) {
      if (bitrateKbps >= 6000) return '1080P 原画';
      if (bitrateKbps >= 3500) return '1080P';
      if (bitrateKbps >= 1800) return '720P';
    }
    return '1080P';
  }
  if (RegExp(r'720p?|超清|\bhd\b', caseSensitive: false).hasMatch(raw)) {
    return '720P';
  }
  if (RegExp(r'540p?|高清', caseSensitive: false).hasMatch(raw)) {
    if (bitrateKbps != null) {
      if (bitrateKbps >= 6000) return '1080P 原画';
      if (bitrateKbps >= 3500) return '1080P';
      if (bitrateKbps >= 1800) return '720P';
    }
    return '540P';
  }
  if (RegExp(r'480p?|\bsd\b', caseSensitive: false).hasMatch(raw)) {
    return '480P';
  }
  if (raw.contains('标清')) {
    return '标清';
  }
  if (RegExp(r'360p?|流畅|极速|省流', caseSensitive: false).hasMatch(raw)) {
    return '流畅';
  }

  if (bitrateKbps != null && bitrateKbps > 0) {
    if (bitrateKbps >= 6000) return '1080P 原画';
    if (bitrateKbps >= 3500) return '1080P';
    if (bitrateKbps >= 1800) return '720P';
    if (bitrateKbps >= 800) return '540P';
    return '480P';
  }

  return '标清';
}

int? _parseLiveBitrateKbps(String lower) {
  final kbpsMatch = RegExp(r'(\d+(?:\.\d+)?)\s*kbps\b').firstMatch(lower);
  if (kbpsMatch != null) {
    final v = double.tryParse(kbpsMatch.group(1)!);
    if (v != null && v > 0) return v.round();
  }
  final mbpsMatch = RegExp(r'(\d+(?:\.\d+)?)\s*mbps\b').firstMatch(lower);
  if (mbpsMatch != null) {
    final v = double.tryParse(mbpsMatch.group(1)!);
    if (v != null && v > 0) return (v * 1000).round();
  }
  final shortM = RegExp(r'(?:蓝光|超清|高清|原画|\s|^)(\d+(?:\.\d+)?)\s*m(?:\b|[\s·)）])')
      .firstMatch(lower);
  if (shortM != null) {
    final v = double.tryParse(shortM.group(1)!);
    if (v != null && v > 0) return (v * 1000).round();
  }
  final shortK = RegExp(r'(?:^|[\s（(·])(\d{3,5})\s*k(?:\b|[\s·)）])')
      .firstMatch(lower);
  if (shortK != null) {
    final v = int.tryParse(shortK.group(1)!);
    if (v != null && v > 0) return v;
  }
  return null;
}

/// Builds deduplicated, human-readable quality entries for playable live streams,
/// appending ` · 线路 N` when multiple lines share a tier.
List<LiveQualityEntry> buildLiveQualityEntries(List<StreamCandidate> streams) {
  final playable = <StreamCandidate>[
    for (final s in streams)
      if (s.isPlayable) s,
  ];
  if (playable.isEmpty) return const <LiveQualityEntry>[];

  final baseLabels = <String>[
    for (final s in playable) formatLiveQualityLabel(s),
  ];
  final totals = <String, int>{};
  for (final label in baseLabels) {
    totals[label] = (totals[label] ?? 0) + 1;
  }

  final seen = <String, int>{};
  final out = <LiveQualityEntry>[];
  for (var i = 0; i < playable.length; i++) {
    final s = playable[i];
    final base = baseLabels[i];
    final count = totals[base] ?? 1;
    final displayLabel = count > 1
        ? '$base · 线路 ${(seen[base] = (seen[base] ?? 0) + 1)}'
        : base;
    out.add(LiveQualityEntry(stream: s, label: displayLabel));
  }
  return out;
}

/// 清晰度档位排序权重（值越大越清晰）
int liveQualityTierRank(String label) => switch (label) {
      '4K' => 90,
      '2K' => 80,
      '1080P 原画' => 70,
      '1080P' => 60,
      '720P' => 50,
      '540P' => 40,
      '480P' => 30,
      '标清' => 20,
      '流畅' => 10,
      '音频' => 1,
      _ => 25,
    };

/// 一条独立的直播线路（可包含多个清晰度档位）
class LiveLineTier {
  const LiveLineTier({
    required this.id,
    required this.label,
    required this.streams,
  });

  final String id;
  final String label;
  final List<StreamCandidate> streams;
}

/// 一个独立的直播清晰度档位（可跨多条线路）
class LiveQualityTier {
  const LiveQualityTier({
    required this.id,
    required this.label,
    required this.rank,
    required this.streams,
  });

  final String id;
  final String label;
  final int rank;
  final List<StreamCandidate> streams;
}

/// 二维「线路 × 清晰度」选择结果
class LiveMatrixSelection {
  const LiveMatrixSelection({
    required this.stream,
    this.lineFallback = false,
    this.qualityFallback = false,
  });

  final StreamCandidate stream;
  final bool lineFallback;
  final bool qualityFallback;
}

/// 直播流候选的二维「线路 × 清晰度」解析矩阵。
///
/// 兼容新旧两类插件：
/// - 新插件显式提供 `line`/`lineId` 与 `quality`/`qualityId`；
/// - 老插件未提供 `line` 字段时，按同一清晰度下的候选次序归为 `线路 1 / 线路 2 ...`
///   （若非技术性 `label` 与清晰度不同则直接保留线路名），不会把线路与清晰度混成一维。
class LiveStreamMatrix {
  LiveStreamMatrix._({
    required this.playable,
    required this.lines,
    required this.qualities,
    required Map<StreamCandidate, String> streamLineIds,
    required Map<StreamCandidate, String> streamLineLabels,
    required Map<StreamCandidate, String> streamQualityIds,
    required Map<StreamCandidate, String> streamQualityLabels,
  }) : _streamLineIds = streamLineIds,
       _streamLineLabels = streamLineLabels,
       _streamQualityIds = streamQualityIds,
       _streamQualityLabels = streamQualityLabels;

  final List<StreamCandidate> playable;
  final List<LiveLineTier> lines;
  final List<LiveQualityTier> qualities;

  final Map<StreamCandidate, String> _streamLineIds;
  final Map<StreamCandidate, String> _streamLineLabels;
  final Map<StreamCandidate, String> _streamQualityIds;
  final Map<StreamCandidate, String> _streamQualityLabels;

  bool get hasMultipleLines => lines.length >= 2;
  bool get hasMultipleQualities => qualities.length >= 2;

  String? lineIdOf(StreamCandidate? stream) {
    if (stream == null) return null;
    final direct = _streamLineIds[stream];
    if (direct != null) return direct;
    for (final s in playable) {
      if (s.url == stream.url) return _streamLineIds[s];
    }
    return null;
  }

  String? lineLabelOf(StreamCandidate? stream) {
    if (stream == null) return null;
    final direct = _streamLineLabels[stream];
    if (direct != null) return direct;
    for (final s in playable) {
      if (s.url == stream.url) return _streamLineLabels[s];
    }
    return null;
  }

  String? qualityIdOf(StreamCandidate? stream) {
    if (stream == null) return null;
    final direct = _streamQualityIds[stream];
    if (direct != null) return direct;
    for (final s in playable) {
      if (s.url == stream.url) return _streamQualityIds[s];
    }
    return null;
  }

  String? qualityLabelOf(StreamCandidate? stream) {
    if (stream == null) return null;
    final direct = _streamQualityLabels[stream];
    if (direct != null) return direct;
    for (final s in playable) {
      if (s.url == stream.url) return _streamQualityLabels[s];
    }
    return null;
  }

  factory LiveStreamMatrix.fromStreams(List<StreamCandidate> streams) {
    final playable = <StreamCandidate>[
      for (final s in streams)
        if (s.isPlayable) s,
    ];
    if (playable.isEmpty) {
      return LiveStreamMatrix._(
        playable: const [],
        lines: const [],
        qualities: const [],
        streamLineIds: const {},
        streamLineLabels: const {},
        streamQualityIds: const {},
        streamQualityLabels: const {},
      );
    }

    final streamLineIds = Map<StreamCandidate, String>.identity();
    final streamLineLabels = Map<StreamCandidate, String>.identity();
    final streamQualityIds = Map<StreamCandidate, String>.identity();
    final streamQualityLabels = Map<StreamCandidate, String>.identity();

    final hasExplicitLine = playable.any(
      (s) =>
          (s.line ?? '').trim().isNotEmpty ||
          (s.lineId ?? '').trim().isNotEmpty,
    );

    final qualityOrder = <String>[];
    final qualityLabelsById = <String, String>{};
    final qualityStreams = <String, List<StreamCandidate>>{};

    // 先解析每条流的清晰度档位
    final perQualityCount = <String, int>{};
    final rawQualities = <({String id, String label})>[];
    for (final s in playable) {
      final qLabel = formatLiveQualityLabel(s);
      final qId = (s.qualityId ?? '').trim().isNotEmpty
          ? s.qualityId!.trim()
          : qLabel;
      rawQualities.add((id: qId, label: qLabel));
      perQualityCount[qId] = (perQualityCount[qId] ?? 0) + 1;
      if (!qualityStreams.containsKey(qId)) {
        qualityOrder.add(qId);
        qualityLabelsById[qId] = qLabel;
        qualityStreams[qId] = <StreamCandidate>[];
      }
      qualityStreams[qId]!.add(s);
      streamQualityIds[s] = qId;
      streamQualityLabels[s] = qLabel;
    }

    // 再解析每条流的独立线路
    final lineOrder = <String>[];
    final lineLabelsById = <String, String>{};
    final lineStreams = <String, List<StreamCandidate>>{};
    final perQualitySeen = <String, int>{};

    for (var i = 0; i < playable.length; i++) {
      final s = playable[i];
      final qId = rawQualities[i].id;
      final String lId;
      final String lLabel;
      final explicitLine = (s.line ?? '').trim();
      final explicitLineId = (s.lineId ?? '').trim();
      if (explicitLine.isNotEmpty || explicitLineId.isNotEmpty) {
        lLabel = explicitLine.isNotEmpty ? explicitLine : explicitLineId;
        lId = explicitLineId.isNotEmpty ? explicitLineId : lLabel;
      } else if (!hasExplicitLine) {
        final idxInQuality = (perQualitySeen[qId] = (perQualitySeen[qId] ?? 0) + 1);
        final inferred = _inferFallbackLineLabel(s, idxInQuality, perQualityCount[qId] ?? 1);
        lLabel = inferred.label;
        lId = inferred.id;
      } else {
        lId = 'default';
        lLabel = '默认线路';
      }

      if (!lineStreams.containsKey(lId)) {
        lineOrder.add(lId);
        lineLabelsById[lId] = lLabel;
        lineStreams[lId] = <StreamCandidate>[];
      }
      lineStreams[lId]!.add(s);
      streamLineIds[s] = lId;
      streamLineLabels[s] = lLabel;
    }

    final lines = <LiveLineTier>[
      for (final id in lineOrder)
        LiveLineTier(
          id: id,
          label: lineLabelsById[id]!,
          streams: List<StreamCandidate>.unmodifiable(lineStreams[id]!),
        ),
    ];

    final qualities = <LiveQualityTier>[
      for (final id in qualityOrder)
        LiveQualityTier(
          id: id,
          label: qualityLabelsById[id]!,
          rank: liveQualityTierRank(qualityLabelsById[id]!),
          streams: List<StreamCandidate>.unmodifiable(qualityStreams[id]!),
        ),
    ]..sort((a, b) => b.rank.compareTo(a.rank));

    return LiveStreamMatrix._(
      playable: List<StreamCandidate>.unmodifiable(playable),
      lines: List<LiveLineTier>.unmodifiable(lines),
      qualities: List<LiveQualityTier>.unmodifiable(qualities),
      streamLineIds: streamLineIds,
      streamLineLabels: streamLineLabels,
      streamQualityIds: streamQualityIds,
      streamQualityLabels: streamQualityLabels,
    );
  }

  static ({String id, String label}) _inferFallbackLineLabel(
    StreamCandidate s,
    int indexInQuality,
    int totalInQuality,
  ) {
    final rawLabel = (s.label ?? '').trim();
    // 若同一清晰度下有多条流且 label 是人类可读线路名（非纯协议/码率），保留其语义；
    // 否则统一归并为「线路 1 / 线路 2」，使同一线路序号能跨清晰度对齐。
    if (totalInQuality > 1 &&
        rawLabel.isNotEmpty &&
        !_looksLikePureTechnicalOrQualityLabel(rawLabel)) {
      return (id: 'line:$rawLabel', label: rawLabel);
    }
    return (id: 'line-$indexInQuality', label: '线路 $indexInQuality');
  }

  static bool _looksLikePureTechnicalOrQualityLabel(String label) {
    final lower = label.toLowerCase();
    return RegExp(
      r'(hls|flv|m3u8|rtmp|kbps|mbps|1080p|720p|540p|480p|360p|4k|2k|原画|蓝光|超清|高清|标清|流畅|音频)',
      caseSensitive: false,
    ).hasMatch(lower);
  }

  /// 切换清晰度：优先保留当前线路；若该线路无此清晰度，则回落到目标清晰度下的首条可用线路。
  LiveMatrixSelection? selectQuality(
    String targetQualityId, {
    StreamCandidate? current,
  }) {
    final tier = qualities
        .where((q) => q.id == targetQualityId || q.label == targetQualityId)
        .firstOrNull;
    if (tier == null || tier.streams.isEmpty) return null;
    final curLineId = lineIdOf(current);
    if (curLineId != null) {
      for (final s in tier.streams) {
        if (_streamLineIds[s] == curLineId) {
          return LiveMatrixSelection(stream: s);
        }
      }
      return LiveMatrixSelection(stream: tier.streams.first, lineFallback: true);
    }
    return LiveMatrixSelection(stream: tier.streams.first);
  }

  /// 切换线路：优先保留当前清晰度；若该线路无此清晰度，则回落到该线路下的最高清晰度。
  LiveMatrixSelection? selectLine(
    String targetLineId, {
    StreamCandidate? current,
  }) {
    final tier = lines
        .where((l) => l.id == targetLineId || l.label == targetLineId)
        .firstOrNull;
    if (tier == null || tier.streams.isEmpty) return null;
    final curQualityId = qualityIdOf(current);
    if (curQualityId != null) {
      for (final s in tier.streams) {
        if (_streamQualityIds[s] == curQualityId) {
          return LiveMatrixSelection(stream: s);
        }
      }
      final best = _highestQualityIn(tier.streams);
      return LiveMatrixSelection(stream: best, qualityFallback: true);
    }
    return LiveMatrixSelection(stream: _highestQualityIn(tier.streams));
  }

  /// 起播失败智能回退：先在同清晰度下换未失败线路；同清晰度耗尽后再按清晰度降级换候选。
  StreamCandidate? pickNextFallback(
    StreamCandidate failed,
    Set<String> failedUrls,
  ) {
    final curQualityId = qualityIdOf(failed);
    if (curQualityId != null) {
      final sameQuality = qualities.where((q) => q.id == curQualityId).firstOrNull;
      if (sameQuality != null) {
        for (final s in sameQuality.streams) {
          if (s.url != failed.url && !failedUrls.contains(s.url)) {
            return s;
          }
        }
      }
    }
    for (final q in qualities) {
      if (q.id == curQualityId) continue;
      for (final s in q.streams) {
        if (s.url != failed.url && !failedUrls.contains(s.url)) {
          return s;
        }
      }
    }
    return null;
  }

  StreamCandidate _highestQualityIn(List<StreamCandidate> candidates) {
    var best = candidates.first;
    var bestRank = liveQualityTierRank(_streamQualityLabels[best] ?? '');
    for (final s in candidates.skip(1)) {
      final r = liveQualityTierRank(_streamQualityLabels[s] ?? '');
      if (r > bestRank) {
        best = s;
        bestRank = r;
      }
    }
    return best;
  }
}

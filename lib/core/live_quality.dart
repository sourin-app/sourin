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

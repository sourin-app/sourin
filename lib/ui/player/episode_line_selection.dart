import '../../core/models.dart';

/// Match a work's episode across lines, without choosing an unrelated first item.
Episode? matchingEpisodeOnLine(Episode? current, Iterable<Episode> episodes) {
  final line = episodes.toList();
  final exact = line.where((e) => e.title == current?.title).toList();
  if (exact.length == 1) return exact.single;
  final order = _episodeNumber(current?.title);
  final numbered = order == null
      ? const <Episode>[]
      : line.where((e) {
          final target = _episodeNumber(e.title);
          return target != null &&
              target.$2 == order.$2 &&
              (target.$1 == null || order.$1 == null || target.$1 == order.$1);
        }).toList();
  if (numbered.length == 1) return numbered.single;
  return current == null && line.length == 1 ? line.single : null;
}

/// Prefer the same episode, then the nearest numbered episode or list position.
/// Explicitly different seasons are never treated as adjacent episodes.
Episode? episodeNearPosition(
  Episode? current,
  Iterable<Episode> episodes, {
  required int currentLineIndex,
}) {
  final line = episodes.toList();
  if (line.isEmpty) return null;
  final exact = matchingEpisodeOnLine(current, line);
  if (exact != null) return exact;
  final number = _episodeNumber(current?.title);
  final candidates = line.where((episode) {
    final other = _episodeNumber(episode.title);
    return number?.$1 == null || other?.$1 == null || other!.$1 == number!.$1;
  }).toList();
  if (candidates.isEmpty) return null;
  if (number != null) {
    Episode? closest;
    int? distance;
    int? closestNumber;
    for (final candidate in candidates) {
      final order = _episodeNumber(candidate.title)?.$2;
      if (order == null) continue;
      final delta = (order - number.$2).abs();
      if (distance == null || delta < distance ||
          (delta == distance && order < closestNumber!)) {
        closest = candidate;
        distance = delta;
        closestNumber = order;
      }
    }
    if (closest != null) return closest;
  }
  return candidates[currentLineIndex.clamp(0, candidates.length - 1)];
}

int? episodeOrdinal(String? title) => _episodeNumber(title)?.$2;

(int?, int)? _episodeNumber(String? title) {
  final text = title?.trim() ?? '';
  final chineseSeasons = RegExp(r'第\s*([^\s第集话回]+?)\s*季')
      .allMatches(text)
      .toList();
  if (chineseSeasons.length > 1) return null;
  final chineseSeason = chineseSeasons.isEmpty
      ? null
      : _seasonNumber(chineseSeasons.single.group(1)!);
  // An explicit but unreadable season must not become an episode-only match.
  if (chineseSeasons.isNotEmpty && chineseSeason == null) return null;
  final season = RegExp(
    r'^S(\d{1,2})[\s._-]*E(\d{1,3})(?:$|\b)',
    caseSensitive: false,
  ).firstMatch(text);
  if (season != null) {
    final number = int.parse(season.group(1)!);
    if (chineseSeason != null && chineseSeason != number) return null;
    return (number, int.parse(season.group(2)!));
  }
  final explicit = RegExp(r'第\s*(\d+)\s*[集话回]').allMatches(text).toList();
  if (explicit.length > 1) return null;
  if (explicit.length == 1) {
    return (chineseSeason, int.parse(explicit.single.group(1)!));
  }
  final ep = RegExp(
    r'^(?:EP(?:ISODE)?|E)\s*(\d{1,3})(?:$|\b)',
    caseSensitive: false,
  ).firstMatch(text);
  if (ep != null) return (chineseSeason, int.parse(ep.group(1)!));
  if (RegExp(r'^\d{1,3}$').hasMatch(text))
    return (chineseSeason, int.parse(text));
  return null;
}

int? _seasonNumber(String text) {
  if (RegExp(r'^\d+$').hasMatch(text)) return int.tryParse(text);
  const digits = {
    '一': 1,
    '二': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };
  if (digits.containsKey(text)) return digits[text];
  final tens = RegExp(r'^([一二两三四五六七八九]?)十([一二三四五六七八九]?)$').firstMatch(text);
  if (tens == null) return null;
  return (digits[tens.group(1)] ?? 1) * 10 + (digits[tens.group(2)] ?? 0);
}

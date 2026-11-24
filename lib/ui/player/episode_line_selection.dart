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

(int?, int)? _episodeNumber(String? title) {
  final text = title?.trim() ?? '';
  final season = RegExp(
    r'^S(\d{1,2})[\s._-]*E(\d{1,3})(?:$|\b)',
    caseSensitive: false,
  ).firstMatch(text);
  if (season != null) {
    return (int.parse(season.group(1)!), int.parse(season.group(2)!));
  }
  final explicit = RegExp(r'第\s*(\d+)\s*[集话回]').allMatches(text).toList();
  if (explicit.length > 1) return null;
  if (explicit.length == 1) return (null, int.parse(explicit.single.group(1)!));
  final ep = RegExp(
    r'^(?:EP|E)\s*(\d{1,3})(?:$|\b)',
    caseSensitive: false,
  ).firstMatch(text);
  if (ep != null) return (null, int.parse(ep.group(1)!));
  if (RegExp(r'^\d{1,3}$').hasMatch(text)) return (null, int.parse(text));
  return null;
}

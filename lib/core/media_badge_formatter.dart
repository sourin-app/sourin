import 'models.dart';

final _fullWidthDigits = RegExp(r'[０-９]');
final _whitespace = RegExp(r'\s+');
final _pureRating = RegExp(
  r'^(?:豆瓣|评分|imdb|tmdb)?\d+(?:\.\d+)?分?$',
  caseSensitive: false,
);
final _yearRegionGenre = RegExp(r'^(?:19|20)\d{2}\s*[/|·・]\s*.+$');
final _pureYear = RegExp(r'^(?:19|20)\d{2}年?$');

final _completedFullPrefix = RegExp(
  r'^全(\d+)[集话話](?:[·・/|｜,，（(]?(?:已)?完结[）)]?)?$',
);
final _completedFullSuffix = RegExp(
  r'^(\d+)[集话話]全(?:[·・/|｜,，（(]?(?:已)?完结[）)]?)?$',
);
final _completedPrefix = RegExp(
  r'^(?:已)?完结(?:[·・/|｜,，]?全?(\d+)[集话話])?$',
);
final _completedLast = RegExp(r'^第(\d+)[集话話][（(]?(?:已)?完结[）)]?$');
final _completedVariety = RegExp(
  r'^(?:全(\d+)期|(\d+)期全|(?:已)?完结[·・/|｜,，]?全?(\d+)期)$',
);

final _ratioUpdate = RegExp(
  r'^(?:更新[至到]|更至|连载至)(?:第)?(\d+)(?:/(\d+)[集话話]|[集话話]/全(\d+)[集话話])(?:[,，].*)?$',
);
final _episodeUpdate = RegExp(
  r'^(?:更新[至到]|更至|连载至)(?:第)?(\d+)[集话話]?$',
);
final _bareEpisode = RegExp(r'^第(\d+)[集话話]$');
final _varietyUpdate = RegExp(
  r'^(?:(?:更新[至到]|更至|连载至)(?:第)?(\d+)期|第(\d+)期|(\d{6,8})期)$',
);

final _movieKeyword = RegExp(
  r'(?:电影|院线|剧场版|\bmovie\b|\bfilm\b)',
  caseSensitive: false,
);
final _nonMovieKeyword = RegExp(
  r'(?:电视剧|剧集|连续剧|动漫|动画|番剧|综艺|纪录片|短剧|少儿|美剧|韩剧|日剧|泰剧|港剧|台剧|国产剧)',
);

String _normalize(String raw) => raw
    .replaceAllMapped(
      _fullWidthDigits,
      (m) => String.fromCharCode(m.group(0)!.codeUnitAt(0) - 0xFEE0),
    )
    .trim();

String? _parseEpisodeOrVarietyStatus(String raw) {
  final trimmed = _normalize(raw);
  if (trimmed.isEmpty) return null;
  if (_pureRating.hasMatch(trimmed) ||
      _yearRegionGenre.hasMatch(trimmed) ||
      _pureYear.hasMatch(trimmed)) {
    return null;
  }

  final compact = trimmed.replaceAll(_whitespace, '');

  final fullPrefix = _completedFullPrefix.firstMatch(compact);
  final fullSuffix = _completedFullSuffix.firstMatch(compact);
  final completed = _completedPrefix.firstMatch(compact);
  final lastCompleted = _completedLast.firstMatch(compact);
  if (compact == '全剧集' ||
      fullPrefix != null ||
      fullSuffix != null ||
      completed != null ||
      lastCompleted != null) {
    final count = int.tryParse(
      fullPrefix?.group(1) ??
          fullSuffix?.group(1) ??
          completed?.group(1) ??
          lastCompleted?.group(1) ??
          '',
    );
    return count != null && count > 0 ? '已完结 · 全$count集' : '已完结';
  }

  final varietyDone = _completedVariety.firstMatch(compact);
  if (varietyDone != null) {
    final count = int.tryParse(
      varietyDone.group(1) ?? varietyDone.group(2) ?? varietyDone.group(3) ?? '',
    );
    return count != null && count > 0 ? '已完结 · 全$count期' : '已完结';
  }

  final ratio = _ratioUpdate.firstMatch(compact);
  if (ratio != null) {
    final available = int.tryParse(ratio.group(1)!);
    final total = int.tryParse(ratio.group(2) ?? ratio.group(3)!);
    if (available == null ||
        total == null ||
        available <= 0 ||
        total <= 0 ||
        available > total) {
      return null;
    }
    return '更新至$available/$total集';
  }

  final variety = _varietyUpdate.firstMatch(compact);
  if (variety != null) {
    final numStr =
        variety.group(1) ?? variety.group(2) ?? variety.group(3) ?? '';
    final parsed = int.tryParse(numStr);
    if (parsed == null || parsed <= 0) return null;
    return numStr.length >= 6 ? '更新至$numStr期' : '更新至第$parsed期';
  }

  final epUpdate = _episodeUpdate.firstMatch(compact);
  if (epUpdate != null) {
    final count = int.tryParse(epUpdate.group(1)!);
    if (count == null || count <= 0) return null;
    return '更新至$count集';
  }

  final bareEp = _bareEpisode.firstMatch(compact);
  if (bareEp != null) {
    final count = int.tryParse(bareEp.group(1)!);
    if (count == null || count <= 0) return null;
    return '更新至$count集';
  }

  return null;
}

bool _looksLikeMovie(MediaItem item, String? sectionTitle) {
  final signals = <String>[
    if (sectionTitle != null && sectionTitle.trim().isNotEmpty) sectionTitle,
    if (item.category != null && item.category!.trim().isNotEmpty)
      item.category!,
    ...item.badges,
  ];
  for (final s in signals) {
    final norm = _normalize(s);
    if (norm.isEmpty) continue;
    if (_movieKeyword.hasMatch(norm)) return true;
    if (_nonMovieKeyword.hasMatch(norm)) return false;
  }
  final note = _normalize(item.note ?? '');
  if (note == '电影' || note == '剧场版' || note == '正片') {
    return true;
  }
  return false;
}

/// Formats a unified status badge for media poster cards.
///
/// Examples: `电影`, `已完结`, `已完结 · 全24集`, `更新至12集`, `更新至13/30集`,
/// `更新至第8期`, `更新至20261214期`.
String? formatMediaStatusBadge(MediaItem item, {String? sectionTitle}) {
  final fromNote = _parseEpisodeOrVarietyStatus(item.note ?? '');
  if (fromNote != null) return fromNote;

  for (final badge in item.badges) {
    final parsed = _parseEpisodeOrVarietyStatus(badge);
    if (parsed != null) return parsed;
  }

  if (_looksLikeMovie(item, sectionTitle)) {
    return '电影';
  }
  return null;
}

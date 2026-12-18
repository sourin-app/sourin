import 'models.dart';

/// 格式化自然日缓存/轮换键（`YYYY-MM-DD`，按传入时钟的本地日历日）。
String formatHomeDateKey(DateTime dt) {
  final y = dt.year.toString().padLeft(4, '0');
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

final RegExp _kDateKeyPattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

/// 校验并规范化自然日键，格式非法时返回 null。
String? normalizeHomeDateKey(String? raw) {
  final trimmed = raw?.trim();
  if (trimmed == null || !_kDateKeyPattern.hasMatch(trimmed)) return null;
  return trimmed;
}

/// 判断首页缓存是否已跨自然日（旧缓存缺失 `cacheDate` 时回退使用 `cachedAt` 的自然日）。
bool isHomeCacheCrossDay({
  String? cacheDate,
  required DateTime cachedAt,
  required DateTime now,
}) {
  final effectiveDate =
      normalizeHomeDateKey(cacheDate) ?? formatHomeDateKey(cachedAt);
  return effectiveDate != formatHomeDateKey(now);
}

/// 跨平台一致的 32 位 FNV-1a 哈希（避免依赖 Dart `String.hashCode` 的进程级随机盐）。
int stableHomeSeed(String input) {
  var hash = 0x811c9dc5;
  for (final unit in input.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0x7fffffff;
  }
  return hash;
}

/// 为指定区块与手动刷新轮次计算请求页码。
///
/// `refreshEpoch == 0` 固定请求第 1 页，避免首屏或同日冷启动发出额外翻页；
/// 手动刷新（`refreshEpoch > 0`）在 `1..windowSize` 间按种子确定性轮换窗口。
int homeSectionPageForEpoch({
  required String dateKey,
  required String sectionId,
  required int refreshEpoch,
  int windowSize = 3,
}) {
  if (refreshEpoch <= 0 || windowSize <= 1) return 1;
  final baseOffset =
      stableHomeSeed('$dateKey::$sectionId::page') % windowSize;
  return ((baseOffset + refreshEpoch) % windowSize) + 1;
}

final RegExp _kTitleNormPattern = RegExp(r'[\s\-_:：·,，.。!！?？/()（）\[\]【】]+');

String normalizeHomeMediaTitle(String raw) =>
    raw.trim().toLowerCase().replaceAll(_kTitleNormPattern, '');

/// 确定性轮换单个首页分区列表，并对近期已看作品做轻度后置降权（保留在组尾，不删除）。
///
/// 种子由 `dateKey + sectionId + refreshEpoch` 决定：
/// - 同一自然日、相同 `refreshEpoch` 下输出完全稳定；
/// - 跨自然日或递增 `refreshEpoch` 后轮换顺序改变。
List<MediaItem> rotateHomeSectionItems(
  List<MediaItem> items, {
  required String dateKey,
  required String sectionId,
  required int refreshEpoch,
  Set<String> watchedIds = const <String>{},
  Set<String> watchedTitles = const <String>{},
}) {
  if (items.length <= 1) return List<MediaItem>.of(items, growable: false);

  final normalizedWatchedIds = <String>{
    for (final id in watchedIds)
      if (id.trim().isNotEmpty) id.trim(),
  };
  final normalizedWatchedTitles = <String>{
    for (final t in watchedTitles)
      if (normalizeHomeMediaTitle(t).isNotEmpty) normalizeHomeMediaTitle(t),
  };

  bool isWatched(MediaItem item) {
    final id = item.id.trim();
    if (id.isNotEmpty) {
      if (normalizedWatchedIds.contains(id)) return true;
      final colon = id.indexOf(':');
      if (colon >= 0) {
        final nativeId = id.substring(colon + 1).trim();
        if (nativeId.isNotEmpty && normalizedWatchedIds.contains(nativeId)) {
          return true;
        }
      }
    }
    if (normalizedWatchedTitles.isNotEmpty) {
      final normTitle = normalizeHomeMediaTitle(item.title);
      if (normTitle.isNotEmpty && normalizedWatchedTitles.contains(normTitle)) {
        return true;
      }
    }
    return false;
  }

  final unwatched = <MediaItem>[];
  final watched = <MediaItem>[];
  for (final item in items) {
    if (isWatched(item)) {
      watched.add(item);
    } else {
      unwatched.add(item);
    }
  }

  final rotatedUnwatched = _deterministicRotate(
    unwatched,
    dateKey: dateKey,
    sectionId: sectionId,
    refreshEpoch: refreshEpoch,
    salt: 'fresh',
  );
  final rotatedWatched = _deterministicRotate(
    watched,
    dateKey: dateKey,
    sectionId: sectionId,
    refreshEpoch: refreshEpoch,
    salt: 'watched',
  );

  return List<MediaItem>.unmodifiable(<MediaItem>[
    ...rotatedUnwatched,
    ...rotatedWatched,
  ]);
}

List<MediaItem> _deterministicRotate(
  List<MediaItem> source, {
  required String dateKey,
  required String sectionId,
  required int refreshEpoch,
  required String salt,
}) {
  final n = source.length;
  if (n <= 1) return source;

  final seed = stableHomeSeed('$dateKey::$sectionId::$refreshEpoch::$salt');
  final indexed = <({MediaItem item, int rank, int orig})>[
    for (var i = 0; i < n; i++)
      (
        item: source[i],
        rank: _rankScore(seed, i, source[i].id, source[i].title),
        orig: i,
      ),
  ];
  indexed.sort((a, b) {
    final cmp = a.rank.compareTo(b.rank);
    if (cmp != 0) return cmp;
    return a.orig.compareTo(b.orig);
  });

  // 额外保证 refreshEpoch > 0 且长度 > 1 时，即便哈希碰撞也会产生非零循环位移。
  final shift = refreshEpoch > 0 ? ((seed ^ refreshEpoch) % (n - 1)) + 1 : 0;
  if (shift == 0) {
    return <MediaItem>[for (final entry in indexed) entry.item];
  }
  return <MediaItem>[
    for (var i = 0; i < n; i++) indexed[(i + shift) % n].item,
  ];
}

int _rankScore(int seed, int index, String id, String title) {
  final key = id.trim().isNotEmpty ? id.trim() : title.trim();
  return stableHomeSeed('$seed::$index::$key');
}

// ═══════════════════════════════════════════════════════════════════════
//  标题匹配度 —— **判据的唯一下拉点**
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么这个文件存在（task-73 的架构判断）
//
// ```text
// 第一版 `titleSimilarity` 写在 `lib/ui/widgets/source_switch_dialog.dart:60`
// —— 那是个 **重 UI 弹层文件**（610 行、依赖 ffi / sourin_api / tokens）。
//
// 搜索页（`search_page.dart`）也要按匹配度排序时，发现它需要同一个函数。
// ⇒ 那一刻就是「该抽出来了」的信号（本仓 `json_utils.dart` 顶部引用的
//    `.trellis/spec/guides/code-reuse-thinking-guide.md` **Pattern 4**）：
//
//   > **Bad**：多个消费者各自把同一份逻辑取出来 —— 这是**重复的契约逻辑**。
//   >          每个消费者都拥有一份私有判据，下一次规则变更会改到一处、
//   >          漏掉另一处。
//   > **Good**：抽成共享工具，各处 import。
// ```
//
// ★ **绝不允许**为了"少改一个 import"就复制第二份 —— 两份判据必然漂移，
//   到时候「搜索页排出来的顺序」和「换源弹层排出来的顺序」会不一致，
//   而用户看到的是**同一个词**的两个排序结果。
//
// # 向后兼容
//
// `source_switch_dialog.dart` 原地 `export` 了本文件 ⇒ 原先
// `import 'widgets/source_switch_dialog.dart';` 的两个调用点
//（`detail_page.dart:51` / `player_page.dart:111`）**一行都不用改**。
// 同 task-58 把 `PlayRequestData` 搬到 `media_session.dart` 后原地 export 的做法。

import 'dart:math' as math;

import 'models.dart';
import 'source_origin_display.dart'
    show EntryQualityCache, parseQualityHeightFromHints, qualityTierForHeight;

/// 标题相似度（0~1）
///
/// # 算法：**字符 bigram 的 Jaccard 相似度**
///
/// ```text
/// "无职转生 第三季 ～到了异世界就拿出真本事～"
/// "无职转生 第三季"
/// → 提取 2 字组 {无职,职转,转生,生 , 第,三季,…}
/// → 交集/并集 = 0.4 左右（B 是 A 的子串，所以不会太高）
/// ```
///
/// ⚠️ 不用「包含即 1.0」—— 那会让《西游记》和《西游记后传》都得满分。
///    bigram 能让「后传」这种差异体现出来。
///
/// 归一化：去掉空格/标点/全角符号，只留汉字字母数字。
double titleSimilarity(String a, String b) {
  // ⚠️ 写成**函数声明**而不是 `final norm = (String s) => ...`
  //    —— 后者会触发 `prefer_function_declarations_over_variables`
  //    （它原来是那样写的，搬过来时顺手按 lint 改了；
  //      **语义逐字相同**，只是绑定形式不同）。
  String norm(String s) =>
      s.replaceAll(RegExp(r'[\s\p{P}\p{S}]+', unicode: true), '').toLowerCase();
  final aa = norm(a);
  final bb = norm(b);
  if (aa.isEmpty || bb.isEmpty) return 0;
  if (aa == bb) return 1;

  Set<String> grams(String s) {
    final out = <String>{};
    // 单字串没有 bigram —— 直接用它自己，否则永远算 0
    if (s.length == 1) out.add(s);
    for (var i = 0; i + 1 < s.length; i++) {
      out.add(s.substring(i, i + 2));
    }
    return out;
  }

  final ga = grams(aa);
  final gb = grams(bb);
  var inter = 0;
  for (final g in ga) {
    if (gb.contains(g)) inter++;
  }
  final union = ga.length + gb.length - inter;
  return union == 0 ? 0 : inter / union;
}

/// 候选标题**覆盖**了多少查询词（0~1）—— 非对称度量
///
/// # 与 [titleSimilarity] 的区别（这是关键，别混用）
///
/// ```text
/// titleSimilarity = |A∩B| / |A∪B|   ← 对称（Jaccard），并集含**两边**的长度
/// titleCoverage   = |A∩B| / |A|     ← 非对称，只除**查询**的长度
/// ```
///
/// # 为什么需要它（实测踩到的坑）
/// ```text
/// 在 某视频站搜索结果里挑"最像的那条"时，用 Jaccard 会**系统性偏低**：
/// 候选标题很长（栏目名/画质/集数/字幕组），把并集撑大 ⇒ 分数被压低。
///
/// 实测（查询「无职转生 第三季」）：
///   正片『无职转生 第三季 到了异世界就拿出真本事』全14话
///     Jaccard 0.286   ← 低于任何合理阈值，**正片被判成不匹配**
///     Coverage 1.000  ← 正确
///   OP「【编曲向】旅人の唄 - 无职转生 OP」
///     Jaccard 0.200
///     Coverage 0.500  ← 正确（只覆盖一半，且不是正片）
/// ```
///
/// # 什么时候用哪个
/// ```text
/// · 比较**两个标题像不像**（换源弹层、搜索排序）⇒ titleSimilarity
///   那里两边都是"作品的标题"，长度量级相当，对称是合理的。
/// · 「这个候选是不是我要找的那部」⇒ titleCoverage
///   这里候选是**网页标题**（天然更长），只该问"它含不含我要的词"。
/// ```
///
/// ⚠️ 大的一侧是**查询**时才用这个函数 —— 若查询比候选长很多，
///    coverage 会偏低（那是"候选覆盖不了查询"，语义上正确）。
double titleCoverage(String query, String candidate) {
  String norm(String s) =>
      s.replaceAll(RegExp(r'[\s\p{P}\p{S}]+', unicode: true), '').toLowerCase();
  final a = norm(query);
  final b = norm(candidate);
  if (a.isEmpty || b.isEmpty) return 0;
  if (a == b) return 1;

  Set<String> grams(String s) {
    final out = <String>{};
    if (s.length == 1) out.add(s);
    for (var i = 0; i + 1 < s.length; i++) {
      out.add(s.substring(i, i + 2));
    }
    return out;
  }

  final ga = grams(a);
  final gb = grams(b);
  if (ga.isEmpty) return 0;
  var inter = 0;
  for (final g in ga) {
    if (gb.contains(g)) inter++;
  }
  // ★ 分母是**查询**的词数（不是并集）—— 这就是"覆盖"的含义
  return inter / ga.length;
}

/// 一组结果里**最像**的那条的相似度 —— 用整组的代表分
///
/// # 为什么用 max 而不是平均
///
/// ```text
/// 一个源返回 30 条时，通常只有 1~2 条是用户要的那部，
/// 其余是该站的无关内容。取**平均**会让"准确命中了 1 条、
/// 另外 29 条是噪声"的源排到很后面 —— 但那个源其实**是最准的**。
/// ```
///
/// ★ 判据与换源弹层（`source_switch_dialog.dart:236`，task-73 之前就在这里）
///   **逐字一致** —— 现在两处调用的是**同一个函数**，不靠"记得改两遍"。
///
/// ⚠️ 空列表必须给 0，不能让它走到 `reduce` 抛
///    （`Bad state: No element`）—— 空组理论上不会出现，
///    但搜索链路的边界（源返回 0 条却有 hit 事件）不能靠"应该不会"。
double bestTitleScore(String keyword, List<MediaItem> items) {
  if (items.isEmpty) return 0;
  var best = 0.0;
  for (final it in items) {
    final s = titleSimilarity(keyword, it.title);
    if (s > best) best = s;
  }
  return best;
}

/// 一组**条目**按与关键词的相似度降序排（稳定）
///
/// ★ 搜索页（`search_page.dart` 的 `_addHit`）与换源弹层
///   （`source_switch_dialog.dart` 的 `hit` 分支）用的是**同一个函数**
///   —— 两处都要「组内最像的排前面」，判据不许各写一遍。
///
/// ⚠️ 换源弹层只显示前 8 条（`candidate.items.take(8)`）⇒
///    排序必须发生在 `take` **之前**，否则最像的那条可能根本不在前 8 条里。
///    （调用点是在 `_candidates.add(...)` 里排完再存 ⇒ 天然满足。）
List<MediaItem> rankItemsByTitleDesc(String keyword, List<MediaItem> items) =>
    stableRankDesc(items, (it) => titleSimilarity(keyword, it.title));

/// 按分数**降序**排列，**同分保持原顺序**（稳定排序）
///
/// # ★★ 为什么必须自己写，不能用 `List.sort`
///
/// ```text
/// Dart 的 `List.sort` **不是稳定排序**（introsort / dual-pivot quicksort）
/// ⇒ 同分的元素相对顺序**不确定**
/// ⇒ 后果：搜索结果会在每次重排时"乱跳"（用户看到列表自己抖动），
///   而且**不可复现** —— 同一关键词搜两次可能得到不同顺序。
/// ```
///
/// # 稳定性怎么保证的
///
/// ```text
/// 不依赖排序算法本身，而是把「原索引」显式做成**次关键字**：
///     先比分数（降序），分数相同则比 `order` 里的原始下标（升序）
/// ⇒ 同分元素的下标是升序的 ⇒ 输出里它们的相对顺序 == 输入顺序。
/// ```
///
/// # 为什么"每次回填后重排"仍然保持到达顺序
///
/// ```text
/// 本函数在**每次**新结果到达后都会被调用一次。归纳：
///   ① 新元素总是 `add` 到末尾 ⇒ 它的下标**最大**
///      ⇒ 在它所属的同分组里排在**最后**（与"后到者靠后"一致）
///   ② 既有同分元素的相对下标顺序不变 ⇒ 上一次的先后被保留
/// ⇒ 到达顺序在同分组内被**逐次保持**，不需要额外记序号。
/// ```
List<T> stableRankDesc<T>(List<T> src, double Function(T) scoreOf) {
  if (src.length < 2) return List<T>.of(src);
  // 分数只算一次（比较函数会被调用 O(n log n) 次）
  final keys = <double>[for (final v in src) scoreOf(v)];
  final order = List<int>.generate(src.length, (i) => i);
  order.sort((a, b) {
    final c = keys[b].compareTo(keys[a]); // 降序
    return c != 0 ? c : a.compareTo(b); // ★ 同分 → 原顺序（稳定）
  });
  return <T>[for (final i in order) src[i]];
}

final RegExp _kPunctuationAndSpace = RegExp(
  r'[\s\p{P}\p{S}]+',
  unicode: true,
);

// 换源只能忽略播放标注，不能使用会同时删除季、部、剧场版等信息的宽松片名。
const _presentationTags =
    r'(?<![a-z0-9])(?:uhd|hdr|blu-?ray|remux|web-?dl|[248]\s*k|(?:2160|1440|1080|720|480)\s*p|fhd|hd|bd|tc|ts|cam)(?![a-z0-9])版?'
    r'|年番|蓝光版?|超清版?|高清版?|标清|枪版'
    r'|(?:国语|粤语|日语|英语|国配|粤配|原声)版?|中文字幕|中字|双语'
    r'|(?:未|无)删减版?|加长纪念版|加长版|纪念版|导演剪辑版|修复版|完整版'
    r'|全\s*\d+\s*[集话期]|更新至\s*\d+\s*[集话期]?|全集';

final RegExp _kCoreModifierPattern = RegExp(
  r'第[一二三四五六七八九十百零\d]+[季部期集话回弹]'
  r'|season\s*\d+'
  r'|(?<![a-z0-9])s0?\d{1,2}(?![a-z0-9])'
  r'|(?<![a-z0-9])(?:part|vol\.?)\s*\d+(?![a-z0-9])'
  r'|(?<![a-z0-9])(?:the\s+movie|ova|oad|ona|sp|tv|movie|film)(?![a-z0-9])'
  r'|剧场版|电影版|大电影|电影|动画版|动画|动漫版|动漫|电视版|剧版|真人版|舞台剧'
  r'|番外篇|番外|特别篇|完结篇|前篇|后篇|上篇|下篇'
  r'|重制版|重置版|剪辑版|精编版'
  '|$_presentationTags',
  caseSensitive: false,
);

final RegExp _kYearTokenPattern = RegExp(r'(?<!\d)(?:19|20)\d{2}(?!\d)');

final RegExp _kUncutTagPattern = RegExp(r'(?:未|无|不)删减');

final List<RegExp> _kNonFeatureClipPatterns = <RegExp>[
  RegExp('删减片段'),
  RegExp('删减'),
  RegExp('片段'),
  RegExp('预告'),
  RegExp('花絮'),
  RegExp('幕后'),
  RegExp('混剪'),
  RegExp('解说'),
  RegExp('揭秘'),
  RegExp('解密'),
  RegExp('解析'),
  RegExp('精讲'),
  RegExp('讲透'),
  RegExp('有声书'),
  RegExp('有声小说'),
  RegExp('听书'),
  RegExp('广播剧'),
  RegExp('沙雕动画'),
  RegExp('动态漫'),
  RegExp('漫剧'),
  RegExp('反应'),
  RegExp('试看'),
  RegExp('宣发'),
  RegExp('特辑'),
  RegExp('彩蛋'),
  RegExp('手书'),
  RegExp('鬼畜'),
  RegExp('吐槽'),
  RegExp('盘点'),
  RegExp('速看'),
  RegExp('几分钟看完'),
  RegExp(r'(?<![a-z0-9])reaction(?![a-z0-9])', caseSensitive: false),
  RegExp(r'(?<![a-z0-9])cut(?![a-z0-9])', caseSensitive: false),
  RegExp(r'(?<![a-z0-9])pv(?![a-z0-9])', caseSensitive: false),
  RegExp(r'(?<![a-z0-9])cm(?![a-z0-9])', caseSensitive: false),
  RegExp(r'(?<![a-z0-9])mv(?![a-z0-9])', caseSensitive: false),
  RegExp(r'(?<![a-z0-9])mad(?![a-z0-9])', caseSensitive: false),
  RegExp(r'(?<![a-z0-9])amv(?![a-z0-9])', caseSensitive: false),
];

/// 提取区分作品本身的核心片名（剔除剧场版/季数/清晰度/语言/版本后缀及标点空白）。
String extractCoreWorkTitle(String title) {
  final raw = title.trim();
  if (raw.isEmpty) return '';
  final strippedModifiers = raw.replaceAll(_kCoreModifierPattern, ' ');
  final normalizedWithYear = strippedModifiers
      .replaceAll(_kPunctuationAndSpace, '')
      .toLowerCase();
  final withoutYear = strippedModifiers
      .replaceAll(_kYearTokenPattern, ' ')
      .replaceAll(_kPunctuationAndSpace, '')
      .toLowerCase();
  if (withoutYear.isNotEmpty) return withoutYear;
  return normalizedWithYear;
}

/// 判断候选标题是否包含非正片短视频噪声词（仅当目标片名本身不含该词时返回 true）。
bool isNonFeatureClipTitle(String candidate, {required String target}) {
  final cleanCand = candidate.trim().replaceAll(_kUncutTagPattern, '');
  if (cleanCand.isEmpty) return false;
  final cleanTarget = target.trim().replaceAll(_kUncutTagPattern, '');
  for (final pattern in _kNonFeatureClipPatterns) {
    if (pattern.hasMatch(cleanCand) && !pattern.hasMatch(cleanTarget)) {
      return true;
    }
  }
  return false;
}

/// 判断搜索候选是否与目标作品正片相关，过滤无关泛词误匹配与非正片短视频噪声。
bool isRelevantWorkMatch(String target, String candidate) {
  final t = target.trim();
  final c = candidate.trim();
  if (t.isEmpty || c.isEmpty) return false;
  if (isNonFeatureClipTitle(c, target: t)) return false;

  final coreTarget = extractCoreWorkTitle(t);
  final coreCand = extractCoreWorkTitle(c);

  if (titleSimilarity(t, c) >= 0.45 || titleCoverage(t, c) >= 0.75) {
    if (coreTarget.isEmpty || coreCand.isEmpty) return true;
    final sharesCore =
        coreCand.contains(coreTarget) ||
        coreTarget.contains(coreCand) ||
        titleCoverage(coreTarget, coreCand) > 0 ||
        titleSimilarity(coreTarget, coreCand) > 0;
    if (sharesCore) return true;
  }

  if (coreTarget.isEmpty || coreCand.isEmpty) return false;
  if (coreTarget.length >= 2 && coreCand.contains(coreTarget)) return true;
  return titleCoverage(coreTarget, coreCand) >= 0.6 ||
      titleSimilarity(coreTarget, coreCand) >= 0.45;
}

final _searchDecoration = RegExp(
  r'(?:(?:(?:19|20)\d\d|[248]k|(?:480|720|1080|2160)p|蓝光|超清|高清|全集)[\s\p{P}]*)+$',
  unicode: true, caseSensitive: false,
);

// 仅剥离片名末尾由第三方源拼接的画质/配音/版本/集数标注（含括号包裹），
// 保留季数、部数、剧场版、年份等作品本体区分信息。
final _switchTrailingPresentationTag = RegExp(
  r'(?:[\s·•|/_-]*(?:'
  r'[(（\[【]\s*(?:(?:'
  '$_presentationTags'
  r')[\s·•|/、,，-]*)+\s*[)）\]】]'
  r'|(?:'
  '$_presentationTags'
  r')'
  r'))+$',
  unicode: true,
  caseSensitive: false,
);

/// 清洗换源弹窗默认搜索词末尾的清晰度/配音/版本噪声（如「作品名4k」「作品名(高清中字)」）。
/// 若清洗后为空则回退返回原词（trim 后），不破坏纯标签片名。
String sanitizeSwitchSearchTitle(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final cleaned = trimmed
      .replaceFirst(_switchTrailingPresentationTag, '')
      .replaceFirst(RegExp(r'[\s·•|/_-]+$'), '')
      .trim();
  return cleaned.isEmpty ? trimmed : cleaned;
}

String _foldTitle(String raw) => String.fromCharCodes(
  raw.runes.map((c) => c >= 0xff01 && c <= 0xff5e ? c - 0xfee0 : c),
).toLowerCase();

String _searchKey(String raw) {
  final folded = _foldTitle(raw)
      .replaceAllMapped(_seasonNumber, _canonicalSeason);
  final key = folded
      .replaceFirst(_searchDecoration, '')
      .replaceAll(_kPunctuationAndSpace, '');
  if (key.isNotEmpty) return key;
  final name = _workIdentity(raw).name;
  return name.isNotEmpty ? name : folded.replaceAll(_kPunctuationAndSpace, '');
}

bool isRelevantSearchTitle(String keyword, String candidateTitle) {
  final query = _searchKey(keyword);
  final title = _searchKey(candidateTitle);
  if (query.isEmpty || title.contains(query)) return true;
  if (title.isEmpty) return false;
  final chars = query.runes.toList();
  final other = title.runes.toList();
  if (query.contains(title)) return other.length >= (chars.length < 4 ? 2 : 3);
  if (chars.length <= 2) {
    var cursor = 0;
    for (final c in other) {
      if (c == chars[cursor] && ++cursor == chars.length) return true;
    }
    return false;
  }
  final unique = chars.toSet();
  if (unique.intersection(other.toSet()).length * 4 < unique.length * 3) return false;
  // 最长连续匹配至少为二，等价于存在共同的相邻字符对。
  final pairs = {for (var i = 1; i < chars.length; i++) (chars[i - 1], chars[i])};
  for (var i = 1; i < other.length; i++) {
    if (pairs.contains((other[i - 1], other[i]))) return true;
  }
  return false;
}

const _sameWorkFloor = 0.90;

double searchTitleScore(
  String keyword,
  String candidateTitle, {
  String? candidateYear,
}) {
  final query = _searchKey(keyword);
  final title = _searchKey(candidateTitle);
  if (query.isEmpty || title.isEmpty) return 0;
  // 搜索键会省略年份，必须先核对作品身份，避免不同年份的重制版拿到满分。
  final sameWork = isExactWorkSwitchMatch(
    keyword,
    candidateTitle,
    candidateYear: candidateYear,
  );
  if (sameWork && query == title) return 1;
  final similarity = titleSimilarity(query, title);
  if (sameWork) return _sameWorkFloor + 0.08 * similarity;
  if (title.contains(query)) return 0.65 + 0.15 * similarity;
  return 0.65 * (0.65 * similarity + 0.35 * titleCoverage(query, title));
}

final _episodeHint = RegExp(
  r'(?:更新(?:至|到)|全|共|第|\bEP?\.?)\s*(\d{1,4})(?![\dPpKk年])\s*(?:集|话|期)?|(?<!\d)(\d{1,4})\s*(?:集全|集|话|期)',
  caseSensitive: false,
);

int extractEpisodeCountHint(MediaItem item) {
  var best = 0;
  for (final text in [item.note, ...item.badges]) {
    if (text == null || text.isEmpty) continue;
    for (final part in text.split(RegExp(r'[，,;；/|·]'))) {
      if (isNonFeatureClipTitle(part, target: '')) continue;
      for (final match in _episodeHint.allMatches(part)) {
        final count = int.parse((match[1] ?? match[2])!);
        if (count > best && count < 1900 && count != 1080) best = count;
      }
    }
  }
  return best;
}

int maxEpisodeHint(Iterable<MediaItem> items) => items.fold<int>(
  0, (best, item) => math.max(best, extractEpisodeCountHint(item)),
);

double dualOverlapRankScore(double similarity, int episodes, int maxEpisodes) {
  final sim = similarity.clamp(0.0, 1.0);
  final coverage = maxEpisodes <= 1
      ? 0.5
      : episodes <= 0
      ? 0.15
      : math.min(1.0, episodes / maxEpisodes);
  final overlap =
      0.50 * sim + 0.25 * coverage + 0.25 * math.sqrt(sim * coverage);
  // 同名档最低 0.45；其他结果即使集数和画质都取上限，也不超过 0.40 × 1.10。
  return sim >= _sameWorkFloor ? overlap : 0.40 * overlap;
}

bool isSameWorkTitleScore(double similarity) => similarity >= _sameWorkFloor;

int _itemQualityRank(MediaItem item, {String? provider}) {
  final colon = item.id.indexOf(':');
  final cleanProvider = provider?.trim();
  final resolvedProvider = (cleanProvider != null && cleanProvider.isNotEmpty)
      ? cleanProvider
      : (colon > 0 ? item.id.substring(0, colon) : item.provider);
  final measured = resolvedProvider == null
      ? null
      : EntryQualityCache.recordOf(resolvedProvider, item.id);
  if (measured != null) {
    return measured.available ? 5 + measured.qualityTier : 0;
  }
  return qualityTierForHeight(
    parseQualityHeightFromHints([
      _foldTitle(item.title),
      item.note,
      ...item.badges,
    ]),
  );
}

/// 仅用于排序的权重，不读取来源名称：
/// 1. 同名正片档（sim >= _sameWorkFloor）严格优先于衍生/年份冲突档；
/// 2. 同名正片档内，清晰度（实测 > 标注，高档位 > 低档位）严格优先于集数覆盖度；
/// 3. 同清晰度档位下，按集数覆盖度与标题匹配度排序；
/// 4. 非同名档位最高不超过 0.40 * 1.09 = 0.436 < 0.45，绝不越过同名正片档。
double rankedMediaScore(
  String keyword,
  MediaItem item,
  int maxEpisodes, {
  int? measuredEpisodes,
  String? provider,
}) {
  final movie = item.category?.contains('电影') ?? false;
  final sim = searchTitleScore(keyword, item.title, candidateYear: item.year);
  final score = dualOverlapRankScore(
    sim,
    measuredEpisodes ?? extractEpisodeCountHint(item),
    movie ? 1 : maxEpisodes,
  );
  final qualityRank = _itemQualityRank(item, provider: provider);
  if (sim >= _sameWorkFloor) {
    return qualityRank * 2.0 + score;
  }
  return score * (1 + qualityRank / 100);
}

final _aliasLetter = RegExp(r'[a-zA-Zａ-ｚＡ-Ｚ]');
final _hanCharacter = RegExp(r'\p{Script=Han}', unicode: true);

final _seasonNumber = RegExp(
  r'第\s*(\d{1,2})\s*季|(?<![a-z0-9])(?:season|s)\s*(\d{1,2})(?![a-z0-9])',
);

String _canonicalSeason(Match match) {
  const digits = '零一二三四五六七八九';
  final n = int.parse((match[1] ?? match[2])!);
  if (n < 10) return '第${digits[n]}季';
  final tens = n < 20 ? '' : digits[n ~/ 10];
  final units = n % 10 == 0 ? '' : digits[n % 10];
  return '第$tens十$units季';
}

final _switchTag = RegExp(
  '$_presentationTags'
  r'|第\s*\d+\s*[集话回]',
);
final _switchYear = RegExp(
  r'(?<!\d)((?:19|20)\d{2})年?版?[\s\p{P}\p{S}]*$',
  unicode: true,
);

({String name, String? year}) _workIdentity(String title) {
  final tagged = _foldTitle(title)
      .replaceAllMapped(_seasonNumber, _canonicalSeason)
      .replaceAll(_switchTag, ' ');
  final year = _switchYear.firstMatch(tagged);
  final name = tagged
      .substring(0, year?.start)
      .replaceAll(_kPunctuationAndSpace, '');
  // 只提取末尾的发行年份，不把《2012》或《2012（2009）》的片名当作年份。
  if (name.isEmpty) {
    return (name: tagged.replaceAll(_kPunctuationAndSpace, ''), year: null);
  }
  return (name: name, year: year?[1]);
}

String? _releaseYear(String? raw) =>
    raw == null ? null : _kYearTokenPattern.stringMatch(_foldTitle(raw));

String? workItemYear(MediaItem item) =>
    _releaseYear(item.year) ?? _workIdentity(item.title).year;

String? workDetailYear(MediaDetail? detail) =>
    _releaseYear(detail?.meta['year']?.toString()) ?? _releaseYear(detail?.year);

/// 季、部、剧场版、番外等仍是片名的一部分；标题与元数据中已知的年份不能冲突。
bool isExactWorkSwitchMatch(
  String targetTitle,
  String candidateTitle, {
  String? targetYear,
  String? candidateYear,
  MediaDetail? candidateDetail,
}) {
  final target = _workIdentity(targetTitle);
  final candidate = _workIdentity(candidateTitle);
  if (target.name.isEmpty || target.name != candidate.name) return false;
  if (isNonFeatureClipTitle(candidateTitle, target: targetTitle)) return false;
  final years = <String>{
    ?target.year,
    ?candidate.year,
    ?_releaseYear(targetYear),
    ?_releaseYear(candidateYear),
  };
  if (candidateDetail != null) {
    final title = candidateDetail.title.trim();
    if (title.isNotEmpty) {
      final detail = _workIdentity(title);
      if (detail.name != target.name ||
          isNonFeatureClipTitle(title, target: targetTitle)) {
        return false;
      }
      if (detail.year != null) years.add(detail.year!);
    }
    final year = workDetailYear(candidateDetail);
    if (year != null) years.add(year);
  }
  return years.length <= 1;
}

bool allowSearchAliasFallback(String keyword) =>
    _aliasLetter.hasMatch(keyword) && !_hanCharacter.hasMatch(keyword);

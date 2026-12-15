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

import 'models.dart';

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

final RegExp _kCoreModifierPattern = RegExp(
  r'第[一二三四五六七八九十百零\d]+[季部期集话回弹]'
  r'|season\s*\d+'
  r'|(?<![a-z0-9])s0?\d{1,2}(?![a-z0-9])'
  r'|(?<![a-z0-9])(?:part|vol\.?)\s*\d+(?![a-z0-9])'
  r'|(?<![a-z0-9])(?:the\s+movie|ova|oad|ona|sp|tv|movie|film|uhd|hdr|bluray|blu-?ray|remux|web-?dl|4k|2k|2160p|1080p|720p|480p|hd|bd|tc|ts|cam)(?![a-z0-9])'
  r'|剧场版|电影版|大电影|电影|动画版|动画|动漫版|动漫|电视版|剧版|真人版|舞台剧'
  r'|番外篇|番外|特别篇|完结篇|前篇|后篇|上篇|下篇'
  r'|蓝光版|蓝光|超清版|超清|高清版|高清|标清|枪版'
  r'|国语版|国语|粤语版|粤语|日语版|日语|英语版|英语|原声版|中文字幕|中字|双语'
  r'|未删减版|未删减|无删减版|无删减|加长纪念版|加长版|纪念版|重制版|重置版|导演剪辑版|剪辑版|修复版|精编版|完整版'
  r'|全\d+[集话期]|更新至\d+[集话期]?|全集',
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

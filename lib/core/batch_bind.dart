// ═══════════════════════════════════════════════════════════════════════
//  番剧批量绑定弹幕 —— 设计说明（先读这里再看代码）
// ═══════════════════════════════════════════════════════════════════════
//
// # Owner 原话
// ```text
// > 再然后再支持一个功能,番剧的批量绑定弹幕,可以互联关系,
// > 你看看怎么设计这个功能好,做好之后再一起提醒我,我来测试
// ```
//
// ───────────────────────────────────────────────────────────────────────
//  ## 一、这个功能到底在解决什么
// ───────────────────────────────────────────────────────────────────────
//
// 现状：绑定是**逐集**做的。用户点进第 1 集 → 搜 → 点一条 → 绑上；
// 换到第 2 集 → 再来一遍。一部 12 集的番要重复 12 次同样的动作，
// 而每次搜索的**结果几乎是同一份**（同一部作品、不同集号）。
//
// ⇒ 批量绑定 = **做一次，铺满整部**。
//
// ───────────────────────────────────────────────────────────────────────
//  ## 二、为什么不能"搜一次然后把结果复制到每一集"
// ───────────────────────────────────────────────────────────────────────
//
// 这是本功能最容易做错的地方，也是我把它单独抽成 core 模块的原因。
//
// ```text
// 弹幕库里「一集」= 一个 episodeId，而**每集的弹幕是独立的**。
// 把第 1 集的 episodeId 铺给 12 集 ⇒ 12 集全都在放第 1 集的弹幕，
// 时间轴、剧情、台词**全错**，而 UI 上看起来"绑定成功"。
// ```
//
// 所以铺开的不是 episodeId，而是**对应关系**：
// ```text
// 我们这边：第 1 集 / 第 2 集 / … / 第 12 集   （本地剧集表，有顺序）
// 弹幕库：  第1话 / 第2话 / … / 第12话        （搜索结果的 episodes，有顺序）
// ⇒ 按**集号**对齐，而不是按数组下标硬配。
// ```
//
// ───────────────────────────────────────────────────────────────────────
//  ## 三、"互联关系"是什么（Owner 提到的那个词）
// ───────────────────────────────────────────────────────────────────────
//
// 指**同一部作品在不同来源之间共享同一份绑定**。
//
// ```text
// 用户在源 A 看《无职转生》绑好了 12 集
// 切到源 B 看同一部《无职转生》⇒ 还要再绑一遍？
// ```
//
// 显然不该。但"同一部作品"需要一个**判据** —— 本仓已有现成的：
// `lib/core/title_match.dart` 的 `titleSimilarity`（bigram Jaccard），
// 换源弹层与搜索排序都在用它，**不另造一套**（两套定义必然漂移）。
//
// ⚠️ 判据必须**保守**：错认成同一部 ⇒ 源 B 被源 A 的弹幕污染，
//    而且用户不会立刻发现。所以：
// ```text
// · 相似度门槛高于自动匹配用的 0.34（那个是"要不要自动绑"，
//   这个是"要不要把 A 的绑定当 B 的"—— 后果更重）
// · 两边**都要有**标题（空标题一律不互联，宁可让用户手绑）
// ```
//
// ───────────────────────────────────────────────────────────────────────
//  ## 四、模块边界（为什么这些逻辑放在 core 而不是 UI）
// ───────────────────────────────────────────────────────────────────────
//
// ```text
// · 纯函数、无 Flutter 依赖 ⇒ 可单测（本功能的对齐规则错一次就是全错，
//   必须有确定性判据钉住，不能只靠手点）
// · UI 只负责"展示计划 + 让用户确认"，不参与对齐决策
// ```
//
// ⚠️ 本文件**不写盘**：产出的是"计划"，落盘由调用方走既有的
//    `saveBinding` / `saveBiliDanmakuBinding`（单一写入口，不新开一条）。

import 'dart:convert';

import 'danmaku.dart';
import 'danmaku_cache.dart';
import 'title_match.dart';
import 'ui_prefs.dart';

/// 批量绑定里"一集要对到哪一条弹幕"。
class BatchBindPlanItem {
  const BatchBindPlanItem({
    required this.episodeIndex,
    required this.episodeId,
    this.episodeTitle = "",
    this.shift = 0,
    this.workTitle = "",
    this.byFallback = false,
  });

  /// 本地第几集（0 基，与 `_epIndex` / `BiliEpisodeBinding.episodeIndex` 同口径）。
  final int episodeIndex;

  /// 弹幕库里那一集的 id。
  final int episodeId;

  /// 那一集在弹幕库里的名字（给用户核对用）。
  final String episodeTitle;

  /// 时间轴偏移秒数。
  final double shift;

  /// 这次铺的是哪部作品（弹幕库侧的名字；空 = 不知道）
  final String workTitle;

  /// 这一行是**按下标退路**配出来的（库那侧没有可解析的集号）
  ///
  /// ★ 必须让用户看见：退路是"顺序猜的"，猜错就是放错集。
  final bool byFallback;

  /// 预览行给人看的名字：`本地第N集 ← 番剧名 · 第M集`
  ///
  /// 2026-10-26：改成**带名字**，不再只有 `E1 -> #123`。
  String get displayName {
    final local = '本地第${episodeIndex + 1}集';
    final work = workTitle.trim();
    final ep = episodeTitle.trim();
    final lib = <String>[
      if (work.isNotEmpty) work,
      if (ep.isNotEmpty) ep,
    ].join(' · ');
    final tail = lib.isEmpty ? '弹幕库 #$episodeId（无名称）' : lib;
    final flag = byFallback ? '（按顺序匹配，请核对）' : '';
    return '$local ← $tail$flag';
  }

  @override
  String toString() =>
      'E${episodeIndex + 1} -> #$episodeId${episodeTitle.isEmpty ? '' : ' ($episodeTitle)'}';
}

/// 批量绑定的完整计划。
class BatchBindPlan {
  const BatchBindPlan({
    required this.items,
    this.workTitle = "",
    this.totalLocal = 0,
    this.unmatchedLocal = const <int>[],
  });

  final List<BatchBindPlanItem> items;

  /// 这次铺的是哪部作品（弹幕库侧的名字）。
  final String workTitle;

  /// 本地一共几集。
  final int totalLocal;

  /// 没对上弹幕的本地集号（0 基）—— **必须如实报给用户**。
  ///
  /// 为���么重要：只报"绑了 9 集"而吞掉"有 3 集没绑"，用户会以为整部都好了，
  /// 直到播到第 10 集发现没弹幕才回来查。
  final List<int> unmatchedLocal;

  int get count => items.length;
  bool get isEmpty => items.isEmpty;

  @override
  String toString() => 'BatchBindPlan(${items.length}/${totalLocal} 集, 未匹配 ${unmatchedLocal.length})';
}

/// Distinct candidate IDs sharing a parsed episode number need a user choice.
Map<int, List<DanmakuMatch>> batchBindConflicts(List<DanmakuMatch> matches) {
  final grouped = <int, Map<int, DanmakuMatch>>{};
  for (final match in matches) {
    final number = episodeNumberFrom(match.episodeTitle);
    if (number == null) continue;
    grouped.putIfAbsent(number, () => <int, DanmakuMatch>{})[match.episodeId] = match;
  }
  return {
    for (final entry in grouped.entries)
      if (entry.value.length > 1) entry.key: entry.value.values.toList(),
  };
}

/// 从剧集标题里抠出**集号**（1 基）；抠不到返回 null。
///
/// # 为什么要认这么多种写法
/// ```text
/// 弹幕库侧：「第1话 我是路飞！」「第01集 xxx」「第 3 话 yyy」
/// 本地侧  ：「第01集」「EP05」「第3集」「12」
/// ```
/// 实测（2026-10-15 打官方 API）三种形态都真实存在，只认一种就会大面积对不上。
///
/// ⚠️ 顺序有讲究：**先认「第N话/集/回/幕」，再认 EP/SP 前缀，最后才是裸数字**。
///    反过来的话，「第2话」里的 2 会被裸数字规则先抢走（结果一样但语义错），
///    而「2024」这种年份会被当成第 2024 集。
int? episodeNumberFrom(String title) {
  final t = title.trim();
  if (t.isEmpty) return null;

  // ① 第N话 / 第N集 / 第N回 / 第N幕（中文最常见的写法）
  final cn = RegExp(r'第\s*(\d{1,4})\s*[话話集回幕]').firstMatch(t);
  if (cn != null) {
    final n = int.tryParse(cn.group(1)!);
    if (n != null && n > 0) return n;
  }

  // ② EP05 / ep5 / SP03 这类前缀
  final ep = RegExp(r'\b(?:ep|sp|e)\s*(\d{1,4})\b', caseSensitive: false).firstMatch(t);
  if (ep != null) {
    final n = int.tryParse(ep.group(1)!);
    if (n != null && n > 0) return n;
  }

  // ③ 整串就是个数字（本地标题有时只有集号）
  final bare = RegExp(r'^(\d{1,4})$').firstMatch(t);
  if (bare != null) {
    final n = int.tryParse(bare.group(1)!);
    if (n != null && n > 0) return n;
  }

  return null;
}

/// 由「本地剧集标题表」+「弹幕库集列表」生成批量绑定计划。
///
/// # 对齐规则（按优先级）
/// ```text
/// ① 两边都能抠出集号 ⇒ **按集号配**（最准：跨过了"顺序不同/缺集"）
/// ② 只有一边能抠出，或都抠不出 ⇒ 退到**按下标顺序配**
/// ③ 数量不等 ⇒ 多出来的一律**不绑**（宁缺勿错），并记进 unmatchedLocal
/// ```
///
/// ⚠️ 规则 ③ 是刻意的：本地 24 集、弹幕库只有 12 集时，
///    硬把后 12 集也塞进去 = 每集都挂着错的时间轴。
///    宁可少绑，也不能错绑 —— 错绑用户看不出，少绑他看得见。
BatchBindPlan buildBatchBindPlan({
  required List<String> localTitles,
  required List<DanmakuMatch> matches,
  String workTitle = "",
}) {
  if (localTitles.isEmpty || matches.isEmpty) {
    return BatchBindPlan(
      items: const <BatchBindPlanItem>[],
      workTitle: workTitle,
      totalLocal: localTitles.length,
      unmatchedLocal: <int>[for (var i = 0; i < localTitles.length; i++) i],
    );
  }

  final byNumber = <int, DanmakuMatch>{};
  final unnumbered = <DanmakuMatch>[];
  for (final m in matches) {
    final n = episodeNumberFrom(m.episodeTitle);
    if (n == null) {
      unnumbered.add(m);
    } else {
      byNumber.putIfAbsent(n, () => m); // 同集号只取第一条（结果已按相似度排过）
    }
  }

  final items = <BatchBindPlanItem>[];
  final unmatched = <int>[];
  var seq = 0; // 退到下标对齐时的游标（★ 只吃 unnumbered 池，见下）

  for (var i = 0; i < localTitles.length; i++) {
    final localNo = episodeNumberFrom(localTitles[i]);
    DanmakuMatch? hit;
    if (localNo != null) {
      hit = byNumber[localNo];
    }
    /*
     * 退路：按下标顺序取，**只从 unnumbered 池里取**。
     *
     * # 为什么不能从整个 matches 里取（2026-10-16 实测踩到）
     *
     * 原来是 `matches[seq]`。当**弹幕库这侧是带集号的**、而本地某一集
     * 在库里没有对应集时，退路会把游标停在一条**已经有主的**记录上：
     *
     * ```text
     * 本地 [第1集, 第2集, 第3集]  库 [第1话(#11), 第3话(#33)]
     *   → 第1集 按集号配 #11
     *   → 第2集 库里没有第2话 ⇒ 退路拿到 matches[1] = #33   ← 错！
     *   → 第3集 按集号配 #33                                ← 和第2集撞了
     * 结果：两集共享同一个 episodeId，第2集放的是第3集的弹幕，
     *       而且 unmatchedLocal 是空的 —— 用户以为全绑好了。
     * ```
     *
     * 这正是本文件开头那条铁律要防的事（错配比不配更糟）。
     * ⇒ 退路只允许消耗**库里没集号**的那些条目（它们本来就没法按号配）；
     *   库这侧带集号却没配上时，老实记进 unmatchedLocal。
     *
     * # ★ 游标只在**真的取用**时推进（2026-10-16 二次实测踩到）
     * ```text
     * 原来 `seq++` 是无条件的。于是「按集号命中」的那些集也会把游标推走：
     *
     *   本地 [第1集, 第2集]   库 [第1话(#11), 下(#88, 无集号)]
     *     → 第1集 按集号配 #11，但 seq 已经被推到 1
     *     → 第2集 想用 unnumbered[1] ⇒ 越界 ⇒ 误报未匹配（其实 #88 就该给它）
     *   实测 count=1 / unmatched=[1]，而正确结果是两集都绑上。
     * ```
     * ⇒ `seq++` 移进「真的取用 unnumbered[seq]」的分支里。
     *   库这侧带集号却没配上时，老实记进 unmatchedLocal。
     */
    var byFallback = false;
    if (hit == null && seq < unnumbered.length) {
      hit = unnumbered[seq];
      seq++; // * 只有**真的取用**了才推进 —— 见下面说明
      byFallback = true; // ★ 这一行是"顺序猜的"，UI 必须标出来
    }
    if (hit == null) {
      unmatched.add(i);
      continue;
    }
    items.add(BatchBindPlanItem(
        episodeIndex: i,
        episodeId: hit.episodeId,
        episodeTitle: hit.episodeTitle,
        shift: hit.shift,
        workTitle: hit.animeTitle,
        byFallback: byFallback,
      ));
  }

  return BatchBindPlan(
    items: items,
    workTitle: workTitle,
    totalLocal: localTitles.length,
    unmatchedLocal: unmatched,
  );
}

/// 互联判据用的门槛。
///
/// 比自动绑定那个 0.34 **高**：那一个是"要不要自动绑"（错了用户能改），
/// 这一个是"要不要把 A 源的绑定当成 B 源的"（错了是**静默污染**，
/// 用户不会立刻发现）。后果更重 ⇒ 判据更严。
const double kInterconnectThreshold = 0.60;

/// 两个标题是不是**同一部作品**（跨源互联的判据）。
///
/// ⚠️ 任一侧标题为空 ⇒ 一律 false。
///    空标题与任何东西相似度都是 0，但更危险的是"两个都空"会被某些
///    实现判成相等 —— 那会把所有没有标题的作品串成一片。
bool looksLikeSameWork(String a, String b) {
  final x = a.trim();
  final y = b.trim();
  if (x.isEmpty || y.isEmpty) return false;
  if (x == y) return true;
  return titleSimilarity(x, y) >= kInterconnectThreshold;
}

/// 在其它来源里找出与 [title] 同一部作品的 (provider, id)。
///
/// [candidates] 每项 = (provider, id, title)。
/// 返回按相似度**降序**排好的结果（同一部作品的多个源）。
List<({String provider, String id, double score})> findInterconnectedSources({
  required String title,
  required List<({String provider, String id, String title})> candidates,
}) {
  final out = <({String provider, String id, double score})>[];
  for (final c in candidates) {
    if (!looksLikeSameWork(title, c.title)) continue;
    out.add((
      provider: c.provider,
      id: c.id,
      score: titleSimilarity(title.trim(), c.title.trim()),
    ));
  }
  out.sort((p, q) => q.score.compareTo(p.score));
  return out;
}

// ═══════════════════════════════════════════════════════════════════════
//  落盘：整部绑定的**弹幕库**对应关系
// ═══════════════════════════════════════════════════════════════════════
//
// ⚠⚠⚠ 2026-10-15（我自己写错过一次，记下来）
// ```text
// 第一版我把这些 episodeId 写进了 `saveBinding`
// （= 外部视频站的 `BiliBinding`）。
//
// 而 `BiliBinding` 被 `_loadBiliDanmaku(cid)` 消费 —— 那是**外部视频站的
// 评论接口**。把弹幕库的 id 往里面塞，下次起播就会拿着
// 弹幕库的 id 去调外部站的接口 ⇒ 请求必失败。
//
// ★ 两个 id 语系**不能混**：它们碰巧都是整数，
//   但各自属于不同的服务。编译器看不出来，只能靠存储分开。
// ```
//
// ⇒ 本模块自带一条**独立**的存储，键与 `BiliBinding` 那套完全分开。

/// 弹幕库整部绑定的存储前缀。
///
/// ⚠️ 与 `dsh.bili.bind.*` **不同命名空间** —— 那一套是外部视频站的。
const String kDanmakuBindPrefix = 'dsh.danmaku.bind';

/// 一部作品的弹幕库绑定（本地第 N 集 → 弹幕库第 M 集）。
class DanmakuBindStore {
  const DanmakuBindStore({
    required this.workTitle,
    required this.episodes,
    this.updatedAt = 0,
  });

  /// 这次铺的是哪部作品（给用户看“绑到哪去了”）。
  final String workTitle;

  /// 本地第 N 集（0 基） → 弹幕库 episodeId。
  final Map<int, int> episodes;

  final int updatedAt;

  bool get isEmpty => episodes.isEmpty;

  Map<String, dynamic> toJson() => <String, dynamic>{
        't': workTitle,
        // 键必须转字符串：JSON 的键只能是字符串。
        'e': <String, int>{
          for (final e in episodes.entries) '${e.key}': e.value,
        },
        'u': updatedAt,
      };

  static DanmakuBindStore? fromJson(Object? j) {
    if (j is! Map) return null;
    final raw = j['e'];
    if (raw is! Map) return null;
    final eps = <int, int>{};
    for (final e in raw.entries) {
      final k = int.tryParse('${e.key}');
      final v = e.value;
      if (k == null || v is! int || v <= 0) continue;
      eps[k] = v;
    }
    return DanmakuBindStore(
      workTitle: j['t'] is String ? j['t'] as String : '',
      episodes: eps,
      updatedAt: j['u'] is int ? j['u'] as int : 0,
    );
  }
}

/// 读一部作品的弹幕库绑定；没有 / 损坏都返回 null（不抛）。
DanmakuBindStore? loadDanmakuBind(String provider, String id) {
  final raw = UiPrefs.get('$kDanmakuBindPrefix.$provider:$id');
  if (raw == null || raw.isEmpty) return null;
  try {
    return DanmakuBindStore.fromJson(jsonDecode(raw));
  } catch (_) {
    // 坏数据不能把播放页拖崩 —— 当成“没绑过”处理。
    return null;
  }
}

/// 写一部作品的弹幕库绑定。
void saveDanmakuBind(String provider, String id, DanmakuBindStore s) {
  UiPrefs.set('$kDanmakuBindPrefix.$provider:$id', jsonEncode(s.toJson()));
}

/// 删一部作品的弹幕库绑定。
void clearDanmakuBind(String provider, String id) {
  UiPrefs.remove('$kDanmakuBindPrefix.$provider:$id');
}

// ═══════════════════════════════════════════════════════════════════════
//  N6（2026-10-27）：弹幕渠道绑定明细与解绑
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么放在这里
// 弹幕信息面板的「绑定」区要逐路显示"每一路绑到了谁"，数据必须**现读**
// 既有绑定存储 —— Owner 口径：用既有绑定记录，不新造存储。
//
// ⚠⚠⚠ Bili 路（外部视频站）的读写归 `bili/bili_bind.dart`：
//    T113c-3 门禁钉死本文件**不许 import** 那边（两个 id 语系隔离，
//    见本文件开头 2026-10-15 的教训）。⇒ 本文件只承载：
//      ① 渠道枚举与"哪路可解绑"的边界纯函数；
//      ② dan-api（弹幕库）路的快照与清除。
//    Bili 路的快照由宿主用 `loadBinding(...)` 现取、解绑用既有的
//    `clearBinding(...)` —— 两路在宿主侧拼行，存储仍各归各家。

/// 弹幕渠道（弹幕信息面板「绑定」区要逐路显示的四路）。
enum DanmakuBindChannel {
  /// 本片源自带（视频本身带的弹幕，强制常开语义）
  sourceNative,

  /// dan-api（弹幕库；绑定记录 = 本文件的 DanmakuBindStore）
  danApi,

  /// 独立弹幕插件（绑定记录 = 本文件的 DanmakuPluginBindStore）
  plugin,

  /// 本机外部（本机弹弹play，指向 127.0.0.1 服务，没有逐片绑定记录）
  localExternal,
}

/// 该渠道是否允许用户解绑。
///
/// 硬边界：
/// - `sourceNative` 本片源自带：强制常开 ⇒ 只显示，不给解绑入口；
/// - `localExternal` 本机外部：没有逐片绑定记录 ⇒ 无可解之物；
/// - `danApi` / `plugin`：各有持久化绑定与解绑抑制记录，允许解绑。
bool danmakuChannelUnbindable(DanmakuBindChannel ch) =>
    ch == DanmakuBindChannel.danApi || ch == DanmakuBindChannel.plugin;

/// 一路绑定在面板「绑定」区上的只读快照。
class DanmakuChannelBinding {
  const DanmakuChannelBinding({
    required this.channel,
    this.workTitle = '',
    this.episodeIndex = 0,
    this.episodeTitle = '',
    this.page = 0,
    this.bindId = 0,
    this.bindKey = '',
    this.pluginId = '',
  });

  final DanmakuBindChannel channel;

  /// 绑定的作品名（空 = 未知）。
  final String workTitle;

  /// 当前集（0 基）。
  final int episodeIndex;

  /// 集名（dan-api 路的存储没有集名 ⇒ 空；独立插件路可带集名）。
  final String episodeTitle;

  /// 兼容保留的序号字段（其它路为 0）。
  final int page;

  /// dan-api 路 = 弹幕库 episodeId；0 = 该集未绑定（或使用字符串 [bindKey]）。
  final int bindId;

  /// 独立弹幕插件的字符串剧集 ID（非整数池 ID 时使用）。
  final String bindKey;

  /// 独立弹幕插件 ID（非插件路为空串）。
  final String pluginId;

  bool get bound => bindId > 0 || bindKey.trim().isNotEmpty;
}

/// dan-api（弹幕库）路的绑定快照：**现读**既有 `DanmakuBindStore`，
/// 不缓存、不落新盘。
DanmakuChannelBinding? loadDanmakuChannelBinding(
  String provider,
  String id,
  int episodeIndex,
) {
  final store = loadDanmakuBind(provider, id);
  final eid = store?.episodes[episodeIndex] ?? 0;
  if (store == null || eid <= 0) return null;
  return DanmakuChannelBinding(
    channel: DanmakuBindChannel.danApi,
    workTitle: store.workTitle,
    episodeIndex: episodeIndex,
    bindId: eid,
  );
}

/// 清除 dan-api（弹幕库）路的绑定。
void clearDanmakuChannelBinding(String provider, String id) =>
    clearDanmakuBind(provider, id);

// ═══════════════════════════════════════════════════════════════════════
//  弹幕解绑与自动匹配抑制持久化（dsh.danmaku.unbind.v1.*）
// ═══════════════════════════════════════════════════════════════════════

const String kDanmakuUnbindPrefix = 'dsh.danmaku.unbind.v1';

String _danmakuUnbindPrefsKey(
  String provider,
  String contentId, {
  String channel = 'danApi',
}) {
  final ch = channel.trim().isEmpty ? 'danApi' : channel.trim();
  return '$kDanmakuUnbindPrefix.$ch:${provider.trim()}:${contentId.trim()}';
}

/// 一部作品在某个弹幕渠道上的解绑/抑制记录。
class DanmakuUnbindRecord {
  const DanmakuUnbindRecord({
    this.suppressAutoMatch = true,
    this.rejectedEpisodeIds = const <int>{},
    this.rejectedWorkKeys = const <String>{},
    this.updatedAtMs = 0,
  });

  /// 是否抑制自动匹配（为 true 时不再自动重绑，等待用户手动绑定或显式恢复）。
  final bool suppressAutoMatch;

  /// 被用户显式解绑/拒绝过的弹幕库 episodeId 集合。
  final Set<int> rejectedEpisodeIds;

  /// 被用户显式解绑/拒绝过的作品特征键集合（见 [danmakuCandidateWorkKey]）。
  final Set<String> rejectedWorkKeys;

  final int updatedAtMs;

  Map<String, dynamic> toJson() => <String, dynamic>{
    's': suppressAutoMatch,
    if (rejectedEpisodeIds.isNotEmpty)
      'e': (rejectedEpisodeIds.toList()..sort()),
    if (rejectedWorkKeys.isNotEmpty) 'w': (rejectedWorkKeys.toList()..sort()),
    'u': updatedAtMs,
  };

  static DanmakuUnbindRecord? fromJson(Object? j) {
    if (j is! Map) return null;
    final suppress = j['s'] is bool ? j['s'] as bool : true;
    final epIds = <int>{};
    final rawEps = j['e'];
    if (rawEps is List) {
      for (final item in rawEps) {
        final v = item is int
            ? item
            : item is num
            ? item.toInt()
            : int.tryParse('$item');
        if (v != null && v > 0) epIds.add(v);
      }
    }
    final workKeys = <String>{};
    final rawWorks = j['w'];
    if (rawWorks is List) {
      for (final item in rawWorks) {
        final s = item?.toString().trim() ?? '';
        if (s.isNotEmpty) workKeys.add(s);
      }
    }
    final updated = j['u'] is num ? (j['u'] as num).toInt() : 0;
    return DanmakuUnbindRecord(
      suppressAutoMatch: suppress,
      rejectedEpisodeIds: Set<int>.unmodifiable(epIds),
      rejectedWorkKeys: Set<String>.unmodifiable(workKeys),
      updatedAtMs: updated,
    );
  }
}

/// 读取某部作品在指定弹幕渠道的解绑记录；无记录或损坏返回 null。
DanmakuUnbindRecord? loadDanmakuUnbindRecord(
  String provider,
  String contentId, {
  String channel = 'danApi',
}) {
  if (provider.trim().isEmpty || contentId.trim().isEmpty) return null;
  final raw = UiPrefs.get(
    _danmakuUnbindPrefsKey(provider, contentId, channel: channel),
  );
  if (raw == null || raw.isEmpty) return null;
  try {
    return DanmakuUnbindRecord.fromJson(jsonDecode(raw));
  } catch (_) {
    return null;
  }
}

/// 记录一次弹幕解绑：追加被拒绝的 episodeId / workKey 并持久化抑制标记。
void recordDanmakuUnbind(
  String provider,
  String contentId, {
  String channel = 'danApi',
  bool suppressAutoMatch = true,
  int? rejectedEpisodeId,
  String? rejectedWorkKey,
}) {
  if (provider.trim().isEmpty || contentId.trim().isEmpty) return;
  final existing = loadDanmakuUnbindRecord(
    provider,
    contentId,
    channel: channel,
  );
  final epIds = <int>{...?existing?.rejectedEpisodeIds};
  if (rejectedEpisodeId != null && rejectedEpisodeId > 0) {
    epIds.add(rejectedEpisodeId);
  }
  final workKeys = <String>{...?existing?.rejectedWorkKeys};
  final cleanedWorkKey = rejectedWorkKey?.trim() ?? '';
  if (cleanedWorkKey.isNotEmpty) {
    workKeys.add(cleanedWorkKey);
  }
  final next = DanmakuUnbindRecord(
    suppressAutoMatch: suppressAutoMatch,
    rejectedEpisodeIds: Set<int>.unmodifiable(epIds),
    rejectedWorkKeys: Set<String>.unmodifiable(workKeys),
    updatedAtMs: DateTime.now().millisecondsSinceEpoch,
  );
  UiPrefs.set(
    _danmakuUnbindPrefsKey(provider, contentId, channel: channel),
    jsonEncode(next.toJson()),
  );
}

/// 解除自动匹配抑制（如用户手动搜索绑定新弹幕或点击「恢复自动匹配」）。
///
/// 当 [clearRejected] 为 true 时连带清空历史拒绝集合并删除整条记录。
void clearDanmakuUnbindSuppression(
  String provider,
  String contentId, {
  String channel = 'danApi',
  bool clearRejected = false,
}) {
  if (provider.trim().isEmpty || contentId.trim().isEmpty) return;
  final key = _danmakuUnbindPrefsKey(provider, contentId, channel: channel);
  if (clearRejected) {
    UiPrefs.remove(key);
    return;
  }
  final existing = loadDanmakuUnbindRecord(
    provider,
    contentId,
    channel: channel,
  );
  if (existing == null) return;
  if (existing.rejectedEpisodeIds.isEmpty && existing.rejectedWorkKeys.isEmpty) {
    UiPrefs.remove(key);
    return;
  }
  final updated = DanmakuUnbindRecord(
    suppressAutoMatch: false,
    rejectedEpisodeIds: existing.rejectedEpisodeIds,
    rejectedWorkKeys: existing.rejectedWorkKeys,
    updatedAtMs: DateTime.now().millisecondsSinceEpoch,
  );
  UiPrefs.set(key, jsonEncode(updated.toJson()));
}

/// 该作品在指定弹幕渠道是否处于「已解绑、抑制自动匹配」状态。
bool isDanmakuAutoMatchSuppressed(
  String provider,
  String contentId, {
  String channel = 'danApi',
}) {
  final rec = loadDanmakuUnbindRecord(provider, contentId, channel: channel);
  return rec?.suppressAutoMatch == true;
}

// ═══════════════════════════════════════════════════════════════════════
//  独立弹幕插件逐集绑定存储（dsh.danmaku.plugin.bind.v1.*）
// ═══════════════════════════════════════════════════════════════════════

const String kDanmakuPluginBindPrefix = 'dsh.danmaku.plugin.bind.v1';

String _pluginDanmakuBindKey(
  String pluginId,
  String provider,
  String contentId,
) =>
    '$kDanmakuPluginBindPrefix.${pluginId.trim()}:${provider.trim()}:${contentId.trim()}';

/// 独立弹幕插件的单集绑定记录。
class DanmakuPluginEpisodeBind {
  const DanmakuPluginEpisodeBind({
    this.workId = '',
    this.workTitle = '',
    required this.episodeId,
    this.episodeTitle = '',
    this.shift = 0,
    this.source = '',
    this.mediaType = '',
  });

  final String workId;
  final String workTitle;
  final String episodeId;
  final String episodeTitle;
  final double shift;
  final String source;
  final String mediaType;

  Map<String, dynamic> toJson() => <String, dynamic>{
    if (workId.isNotEmpty) 'wid': workId,
    if (workTitle.isNotEmpty) 'wt': workTitle,
    'eid': episodeId,
    if (episodeTitle.isNotEmpty) 'et': episodeTitle,
    if (shift != 0) 'sh': shift,
    if (source.isNotEmpty) 'src': source,
    if (mediaType.isNotEmpty) 'mt': mediaType,
  };

  static DanmakuPluginEpisodeBind? fromJson(Object? j) {
    if (j is! Map) return null;
    final eid = j['eid']?.toString().trim() ?? '';
    if (eid.isEmpty) return null;
    final shiftRaw = j['sh'];
    final shift = shiftRaw is num
        ? shiftRaw.toDouble()
        : double.tryParse('${shiftRaw ?? ''}') ?? 0.0;
    return DanmakuPluginEpisodeBind(
      workId: j['wid']?.toString() ?? '',
      workTitle: j['wt']?.toString() ?? '',
      episodeId: eid,
      episodeTitle: j['et']?.toString() ?? '',
      shift: shift.isFinite ? shift : 0.0,
      source: j['src']?.toString() ?? '',
      mediaType: j['mt']?.toString() ?? '',
    );
  }
}

/// 一部作品在某个独立弹幕插件上的逐集绑定表。
class DanmakuPluginBindStore {
  const DanmakuPluginBindStore({
    required this.pluginId,
    this.workId = '',
    this.workTitle = '',
    this.episodes = const <int, DanmakuPluginEpisodeBind>{},
    this.updatedAtMs = 0,
  });

  final String pluginId;
  final String workId;
  final String workTitle;
  final Map<int, DanmakuPluginEpisodeBind> episodes;
  final int updatedAtMs;

  bool get isEmpty => episodes.isEmpty;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'pid': pluginId,
    if (workId.isNotEmpty) 'wid': workId,
    if (workTitle.isNotEmpty) 'wt': workTitle,
    'e': <String, dynamic>{
      for (final entry in episodes.entries)
        '${entry.key}': entry.value.toJson(),
    },
    'u': updatedAtMs,
  };

  static DanmakuPluginBindStore? fromJson(Object? j, {String fallbackPluginId = ''}) {
    if (j is! Map) return null;
    final raw = j['e'];
    if (raw is! Map) return null;
    final eps = <int, DanmakuPluginEpisodeBind>{};
    for (final entry in raw.entries) {
      final k = int.tryParse('${entry.key}');
      if (k == null || k < 0) continue;
      final parsed = DanmakuPluginEpisodeBind.fromJson(entry.value);
      if (parsed != null) eps[k] = parsed;
    }
    final pid = (j['pid']?.toString().trim() ?? '').isNotEmpty
        ? j['pid'].toString().trim()
        : fallbackPluginId.trim();
    return DanmakuPluginBindStore(
      pluginId: pid,
      workId: j['wid']?.toString() ?? '',
      workTitle: j['wt']?.toString() ?? '',
      episodes: Map<int, DanmakuPluginEpisodeBind>.unmodifiable(eps),
      updatedAtMs: j['u'] is num ? (j['u'] as num).toInt() : 0,
    );
  }
}

/// 读取独立弹幕插件的逐集绑定表；无记录或损坏返回 null。
DanmakuPluginBindStore? loadPluginDanmakuBind(
  String pluginId,
  String provider,
  String contentId,
) {
  if (pluginId.trim().isEmpty ||
      provider.trim().isEmpty ||
      contentId.trim().isEmpty) {
    return null;
  }
  final raw = UiPrefs.get(_pluginDanmakuBindKey(pluginId, provider, contentId));
  if (raw == null || raw.isEmpty) return null;
  try {
    return DanmakuPluginBindStore.fromJson(
      jsonDecode(raw),
      fallbackPluginId: pluginId,
    );
  } catch (_) {
    return null;
  }
}

/// 写入独立弹幕插件的逐集绑定表。
void savePluginDanmakuBind(
  String pluginId,
  String provider,
  String contentId,
  DanmakuPluginBindStore store,
) {
  if (pluginId.trim().isEmpty ||
      provider.trim().isEmpty ||
      contentId.trim().isEmpty) {
    return;
  }
  UiPrefs.set(
    _pluginDanmakuBindKey(pluginId, provider, contentId),
    jsonEncode(store.toJson()),
  );
}

/// 更新或插入独立弹幕插件的单集绑定并落盘。
DanmakuPluginBindStore upsertPluginDanmakuEpisodeBind(
  String pluginId,
  String provider,
  String contentId, {
  required int episodeIndex,
  required DanmakuPluginEpisodeBind bind,
  String? workId,
  String? workTitle,
}) {
  final existing = loadPluginDanmakuBind(pluginId, provider, contentId);
  final nextEps = <int, DanmakuPluginEpisodeBind>{...?existing?.episodes};
  nextEps[episodeIndex] = bind;
  final next = DanmakuPluginBindStore(
    pluginId: pluginId.trim(),
    workId: (workId ?? '').trim().isNotEmpty
        ? workId!.trim()
        : (bind.workId.isNotEmpty ? bind.workId : (existing?.workId ?? '')),
    workTitle: (workTitle ?? '').trim().isNotEmpty
        ? workTitle!.trim()
        : (bind.workTitle.isNotEmpty
              ? bind.workTitle
              : (existing?.workTitle ?? '')),
    episodes: Map<int, DanmakuPluginEpisodeBind>.unmodifiable(nextEps),
    updatedAtMs: DateTime.now().millisecondsSinceEpoch,
  );
  savePluginDanmakuBind(pluginId, provider, contentId, next);
  return next;
}

/// 清除独立弹幕插件的逐集绑定表。
void clearPluginDanmakuBind(
  String pluginId,
  String provider,
  String contentId,
) {
  if (pluginId.trim().isEmpty ||
      provider.trim().isEmpty ||
      contentId.trim().isEmpty) {
    return;
  }
  UiPrefs.remove(_pluginDanmakuBindKey(pluginId, provider, contentId));
}

// ═══════════════════════════════════════════════════════════════════════
//  老用户遗留内置外部视频站弹幕数据静默清理（幂等、不抛异常）
// ═══════════════════════════════════════════════════════════════════════

const String _kLegacyExtVideoToken = 'bili';
const String _kLegacyMopenToken = 'mopen';
const String _kLegacyExtVideoBindPrefix = 'dsh.$_kLegacyExtVideoToken.';
const String _kLegacyExtVideoDanmakuPrefix = 'dsh.danmaku.$_kLegacyExtVideoToken.';
const String _kLegacyMopenDanmakuPrefix = 'dsh.danmaku.$_kLegacyMopenToken.';
const String _kBindingControlPrefix = 'dsh.danmaku.binding.control.v1.';
const String _kLegacyExtFeedExternal = '${_kLegacyExtVideoToken}External';
const String _kLegacyExtFeedSource = '${_kLegacyExtVideoToken}Source';

/// 幂等静默清理老用户遗留的内置外部视频站弹幕偏好与磁盘缓存：
/// 1. 删除旧偏好键（`dsh.<legacy>.*`、`dsh.danmaku.<legacy>.*`、`dsh.danmaku.mopen.*`）及旧渠道控制项；
/// 2. 迁移 `danmaku.feeds.enabled`（移除旧直连项，将旧内置片源项规范为 `sourceNative`）；
/// 3. 静默清理磁盘缓存中的旧渠道文件。
///
/// 全程不抛异常、不阻塞、不弹提示；返回实际清理/迁移的条目数。
Future<int> purgeLegacyExternalVideoDanmakuData() async {
  var cleaned = 0;
  try {
    for (final key in UiPrefs.keys) {
      if (key.startsWith(_kLegacyExtVideoBindPrefix) ||
          key.startsWith(_kLegacyExtVideoDanmakuPrefix) ||
          key.startsWith(_kLegacyMopenDanmakuPrefix)) {
        UiPrefs.remove(key);
        cleaned++;
        continue;
      }
      if (key.startsWith(_kBindingControlPrefix)) {
        final encoded = key.substring(_kBindingControlPrefix.length);
        try {
          final decoded = jsonDecode(utf8.decode(base64Url.decode(encoded)));
          if (decoded is List &&
              decoded.length >= 4 &&
              decoded[3]?.toString() == _kLegacyExtVideoToken) {
            UiPrefs.remove(key);
            cleaned++;
          }
        } catch (_) {}
      }
    }

    final rawFeeds = UiPrefs.get('danmaku.feeds.enabled');
    if (rawFeeds != null) {
      final orig = rawFeeds
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      final next = <String>[];
      var changed = false;
      for (final item in orig) {
        if (item == _kLegacyExtFeedExternal) {
          changed = true;
          continue;
        }
        final mapped = item == _kLegacyExtFeedSource ? 'sourceNative' : item;
        if (mapped != item) changed = true;
        if (!next.contains(mapped)) {
          next.add(mapped);
        } else {
          changed = true;
        }
      }
      if (changed) {
        UiPrefs.set('danmaku.feeds.enabled', next.join(','));
        cleaned++;
      }
    }
  } catch (_) {}

  try {
    cleaned += await DanmakuDiskCache.instance.removeByChannelWire(
      _kLegacyExtVideoToken,
    );
    cleaned += await DanmakuDiskCache.instance.removeByChannelWire(
      _kLegacyMopenToken,
    );
  } catch (_) {}

  return cleaned;
}
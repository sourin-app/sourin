// ═══════════════════════════════════════════════════════════════════════
//  双区间时间轴（四个实心大箭头）
// ═══════════════════════════════════════════════════════════════════════
//
// # 四个箭头分别表示片头和片尾的两个端点，时间重叠时仍需可独立拖动。
//
// 用户还专门**放大截图**给我看：两个大箭头**尖端相对、靠在一起**，
// 形成一个「**领结 / 蝴蝶结**」；实心、比轨道细线高得多。
//
// # 我前两版差在哪
//
// ```text
// 第一版：竖线 + 顶部圆点
//         → 看不出方向（竖线只标位置，不表达"从这跳到那"）
//         → 两端时间相同时完全重叠，只能抓到一个
// 第二版：细三角 + 白描边 + minGap = arrowW + 2
//         → 箭头太细，难以辨认
//         → minGap 算错了，两个箭头**重叠 11px**（见下）
// ```
//
// # ★★★ 关键：`minGap` 必须是 `2 × arrowW`，不是 `arrowW + 2`
//
// 领结的形成条件是**两个尖端落在同一个 x**：
// ```text
// 朝右箭头（tip 在 T）:  箭身占 [T-aw, T]
// 朝左箭头（tip 在 T）:  箭身占 [T  , T+aw]
//                        ─────────────────
// 合起来                [T-aw, T+aw]   ← 对称领结，宽 2·aw
// ```
// 所以「让两个端点重合时形成领结」= 让两个 **tip** 落在同一个 x。
//
// 而端点的 `drawX` **就是 tip 的 x**（不是箭身左边）——
// 于是重合时 tip 相同 → **天然就是领结**，根本不需要偏移量！
//
// 我第二版把 `drawX` 当成"箭身左边"用，又加了
// `minGap = arrowW + 2` 的错开 —— 两处语义不一致，结果箭身互相压了 11px，
// 看起来是一个歪的实心块而不是领结。
//
// # ★★ 「位置不重叠」怎么满足（用户明确要求）
//
// 用户要的是"时间重叠但位置不重叠"。领结的两个三角**尖端相接**，
// 视觉上是两个独立箭头（不是一坨）—— 这就满足了"看得清"。
//
// 而**抓取**用的是**箭身中心**而不是尖端：
// ```text
// 朝右箭头 箭身中心 = tip - aw/2     （在交点左侧）
// 朝左箭头 箭身中心 = tip + aw/2     （在交点右侧）
// ```
// 两个中心相距 `aw`（17px），各自可点 —— 这就满足了"抓得到"。
//
// ⚠️ 如果命中判定也用尖端，两个箭头尖端同 x → 距离都是 0 →
//    永远只能抓到第一个，用户会以为"另一个箭头点不动"。
//
// # 退化情况：**同向**两箭头重叠
//
// 正常数据下不会发生（片头 < 片尾 是硬约束）。但极端情况存在：
// ```text
// 片头 0-0（零长度）+ 片尾 0-100  → introStart 与 outroStart 都是"朝右"
//                               → 箭身完全重合，抓不开
// ```
// 所以对**同向且 tip 距离 < arrowW** 的对，把后者右移 `arrowW + 2`。
// 领结（异向）**不受影响** —— 那正是我们要的形态。

import 'dart:math' as math;

// ★ `DragStartBehavior` 只在 gestures 里导出（material_ui 不转出它）
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:material_ui/material_ui.dart';
import '../../ui/app_palette.dart';

import 'skip_marker_dialog.dart' show SkipEdge;

/// 箭头宽度（沿时间轴方向）
///
/// ⚠️ 这是**唯一**的箭头宽度常量（2026-09-24 统一）——
///    同文件里原来还有一对死代码 `_arrowW = 17` / `_inset`，已删除。
///    两个值并存时"改了没反应"，极难查（详见 `_SkipTimelineState` 里的说明）。
///
/// ⚠️ 这个值同时决定三件事，改它要一起想：
/// ```text
/// ① 箭身的胖瘦
/// ② 左右两端的留白（`kArrowInset`）—— 否则箭头会被裁掉
/// ③ 领结的宽度（= 2 × 箭头宽）
/// ```
const double kArrowW = 16;

/// 左右留白
///
/// 朝右的箭头箭身在 tip **左侧**，所以 tip 在 `x=0` 时箭身会跑到画布外
/// 被裁掉。同理朝左的箭头在最右侧。留出一个箭宽就恰好放得下：
/// ```text
/// introStart tip 在 inset          → 箭身 [0, inset]
/// outroEnd   tip 在 w - inset      → 箭身 [w-inset, w]
/// ```
const double kArrowInset = kArrowW;

/// 每个端点的箭头方向
///
/// ```text
/// 区间**开始** → 朝右（"从这里开始跳"）
/// 区间**结束** → 朝左（"跳到这里为止"）
/// ```
bool skipEdgePointsRight(SkipEdge e) =>
    e == SkipEdge.introStart || e == SkipEdge.outroStart;

/// 两个刻度标签**是否挤在一起**（该让位了）
///
/// ══════════════════════════════════════════════════════════════════════
/// ★★★ 2026-10-02：真机截图发现的丑（`.probe\t465-02-布局.png` 放大 10 倍）
/// ══════════════════════════════════════════════════════════════════════
///
/// 位置在 0 时，播放头 x == `kArrowInset`（= 21），而静态起点标签
/// **也**画在 `kArrowInset` ⇒ 两串字完全重叠：
/// ```text
/// ▶ 0:00      ← 当前时间（foreground，w600）
/// 0:00        ← 静态起点（mutedForeground）
/// 叠成一团糊字：放大图里是「▶0(0)0-00」
/// ```
/// 播放到最右端时同理（`xOf(total) == trackRight`）。
///
/// # 为什么"静态标签让位"而不是"把当前时间挪开"
///
/// 当前时间**必须**贴着播放头 —— 它和轨道位置是同一个语义，
/// 挪开就变成"数字和画面对不上"，那比重叠更糟。
/// 而静态起点/终点标签在**重叠的那一刻本来就是冗余的**：
/// 位置 0 时 `▶ 0:00` 说的就是起点，再画一个 `0:00` 毫无信息量。
/// ⇒ 重叠时**只画当前时间**，信息量不减、观感干净。
///
/// # 为什么抽成**纯函数**（而不是留在 painter 里）
///
/// 判据必须与结论**同层**。这个决定只依赖两个矩形，
/// 留在 `paint()` 里就只能靠"渲染出图再数像素"来验证（贵且脆）。
/// 抽出来之后可以直接喂矩形断言边界（见 `test/t466_tick_label_overlap_test.dart`）。
///
/// ⚠️ [pad] 默认 4px：只判 `overlaps` 的话，两串字**紧挨着**（差 1px）
///    仍然很难看 —— 要的是"挨得太近就让位"，不是"压上了才让位"。
bool tickLabelsCollide(Rect a, Rect b, {double pad = 4.0}) =>
    a.inflate(pad).overlaps(b);

/// 未设置的端点，幽灵箭头该画在哪（task-28 ㉝）
///
/// ══════════════════════════════════════════════════════════════════════
/// # 用户原话（逐字）
/// ══════════════════════════════════════════════════════════════════════
///
/// > 片头片尾 设置根本不好用，**片头的开始和片尾开始都在最前面**
/// > **片头的结尾和片尾的结尾都在最后面**，应该是片头的设置，
/// > 开始与结束都在最前面 **是一对的**，然后。片尾。的设置
/// > **都在最后面，并且是一对的**  你现在的设计完全就是。违反操作直觉
///
/// # 改之前（用户抱怨的那个）
///
/// 旧写法**只按箭头方向**定位：
/// ```dart
/// final ghostTip = right ? inset + arrowW : (size.width - inset - arrowW);
/// ```
/// ```text
/// 两个「开始」（都朝右）→ 都贴最左 ⇒ **完全重合**
/// 两个「结束」（都朝左）→ 都贴最右 ⇒ **完全重合**
/// ```
/// 实测（轴宽 800）：`introStart x=42.0` 与 `outroStart x=42.0` **同一点**，
/// `introEnd x=758.0` 与 `outroEnd x=758.0` **同一点**。
/// 渲染出来**只有两个**幽灵箭头（`.probe/t33_unset.png`），
/// 用户分不清哪个是片头、哪个是片尾。
///
/// # 现在：每个幽灵**贴着自己的同伴**，形成两对
///
/// ```text
/// [片头开始][片头结束] ················ [片尾开始][片尾结束]
///   ↑ 片头一对，在**最前**（左）           ↑ 片尾一对，在**最后**（右）
/// ```
///
/// # ★ 为什么偏移用 `kGhostPairGap` 而不是"均匀铺开"
///
/// ```text
/// 均匀铺开（4 等分）→ 幽灵落在时间轴**中段**
///   而"片尾"语义上就该在**末尾**。中段的幽灵会告诉用户
///   "片尾在这里" —— 那是**错误信息**。
/// 贴着同伴 → 位置本身就在表达"这一对管哪一段"：片头靠前、片尾靠后。
/// ```
///
/// # ★ 偏移量为什么取 `kGhostPairGap`
///
/// 两个约束要同时满足：
/// ```text
/// 下界：要 > 箭头宽（kArrowW=21），否则两个幽灵**看起来还是叠在一起**
/// 上界：要远小于轴长，否则"片头结束"跑到轴中间，
///       会被误读成"片头有 50 秒那么长"（幽灵位置 = 假的时间信息）
/// ```
/// 取 `kArrowW + 8 = 29`：比一个箭头宽再多 8px ——
/// 足够分辨成两个独立箭头，又仍在"最前/最后"的语义范围内。
double ghostTipFor({
  required SkipEdge edge,
  required double width,
  required double inset,
  required double arrowW,
}) {
  // 片头开始尖端对齐轨道起点（00:00），片尾结束尖端对齐轨道终点（总时长）。
  // 同组一对异向相向，只需极小尖端间隙即可零重叠且独立可抓。
  final leftMost = inset;
  final rightMost = math.max(inset, width - inset);
  final span = math.max(0.0, rightMost - leftMost);
  final gap = math.min(
    kGhostPairGap,
    math.max(0.0, (span - arrowW * 2) / 2),
  );

  switch (edge) {
    case SkipEdge.introStart:
      return leftMost;
    case SkipEdge.introEnd:
      return leftMost + gap;
    case SkipEdge.outroStart:
      return rightMost - gap;
    case SkipEdge.outroEnd:
      return rightMost;
  }
}

/// 幽灵箭头成对时，两个尖端之间的最小视觉间隙（同组异向相向，零重叠且自然紧凑）。
const double kGhostPairGap = 4.0;

/// 秒 → `12:34` / `1:02:03` —— 时间轴**刻度文字**用
///
/// ⚠️ 与 `skip_marker_dialog.dart` 的 `_fmtSeconds` **逻辑相同但独立**：
/// ```text
/// _fmtSeconds : 弹窗四行读数用（私有，`String _fmtSeconds(int sec)`）
/// _fmtClock   : 时间轴画布里用（本函数）
/// ```
/// ★ 为什么不共用：`skip_timeline.dart` **不能** import 弹窗文件
///   （弹窗反过来 import 它 ⇒ 循环依赖）。
///   ⇒ 两份实现是**结构性**的，不是偷懒。
///   ⚠️ 但格式**必须一致** —— 否则"时间轴写 00:12、读数行写 12"
///      会让人以为是两个不同的东西。改动其一时记得同步。
///
/// ⚠️ 参数是 `num`（不是 `int`）：时间轴的 `position` / `total` 是 `double`
///    （拖动时是小数秒）。
String _fmtClock(num sec) {
  final t = sec.isFinite ? sec.round() : 0;
  final h = t ~/ 3600;
  final m = (t % 3600) ~/ 60;
  final s = t % 60;
  String p(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '${p(h)}:${p(m)}:${p(s)}' : '${p(m)}:${p(s)}';
}

// ═══════════════════════════════════════════════════════════════════════
//  ★★★ 配对配色 —— **全局唯一来源**（task㉝）
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么必须抽成公开函数
//
// 现在有**两处**要用"片头色 / 片尾色"：
// ```text
// ① 时间轴上的箭头（`_SkipTimelinePainter`）
// ② 弹窗四行左侧的**配对色条**（`_EdgeRow.accent`，task㉝ 新增）
// ```
// 而这两处**必须是同一个颜色** —— 用户就是靠"行上的色条"和
// "轴上的箭头"颜色一致，才能把"我调的这一行"和"轴上哪个箭头"对上。
//
// ★ 如果两处各写一份常量，将来改了一处就会**静默漂移**：
//   色条还是琥珀、箭头变成别的色 ⇒ 用户对不上，而测试可能还是绿的。
//   这个项目已经踩过同类坑（`skip_timeline.dart` 里 `_arrowW` 与
//   `kArrowW` 两份常量，注释里明确记着"将来谁改一个会以为改了另一个"）。
//
// ⇒ 所以：**颜色只在下面两个函数里定义**，画笔和色条都调它们。
//
// # 浅色主题为什么要压暗（原有结论，照搬）
//
// 原版 `#e8b04b` 是给**深色**播放器底做的。本机浅色主题下轨道是
// `colors.secondary` ≈ `#E8EAF0`（接近白），对比度只有 **1.69:1** ——
// 箭头会糊在轨道上。所以浅色下压暗、**不动色相**：
// ```text
// 琥珀 #e8b04b → #A8720A   对比度 ≈ 3.6:1
// 蓝   #5b8cff → #1F4FD8   对比度 ≈ 5.5:1
// ```

/// 片头色（琥珀）—— 时间轴箭头与配对色条**共用**
Color skipIntroColor(Brightness b) =>
    b == Brightness.light ? const Color(0xFFA8720A) : const Color(0xFFE8B04B);

/// 片尾色（蓝）—— 时间轴箭头与配对色条**共用**
///
/// ⚠️ 与片头用**两个颜色**是有意的：两个区间在时间轴上可能挨得很近，
///    同色的话分不清哪个是哪个。
Color skipOutroColor(Brightness b) =>
    b == Brightness.light ? const Color(0xFF1F4FD8) : const Color(0xFF5B8CFF);

/// 秒 → tip x —— **全局唯一**的时间↔像素换算
///
/// # 为什么要抽成一个函数（2026-09-24）
///
/// 这个式子原来在**两处**各写了一遍：
/// ```text
/// ① computeSkipTips 里的 xOf()   ← 几何纯函数，单测断言的对象
/// ② 画家的 xOf()                 ← 真正画到屏幕上的
/// ```
/// 两份实现"看起来一样"，但只要有一处被改动（比如给 `span` 加个下限、
/// 或换掉 `clamp` 的写法），**单测断言的几何和实际画出来的就不是同一个东西** ——
/// 测试全绿，箭头却画错位。这类"测试和生产各算一遍"是最隐蔽的漂移来源。
///
/// 所以统一成这一个函数，三处共用（几何解算 / 绘制 / 播放头）。
///
/// ⚠️ 它与 `_SkipTimelineState.secOf`（x → 秒）必须**互为逆函数**，
///    否则拖拽时箭头跟不上手指（或者反过来飞出去）。
double xOfTip({
  required double width,
  required double total,
  required num sec,
}) {
  final span = math.max(width - kArrowInset * 2, 1.0);
  return kArrowInset + span * (sec / math.max(total, 1)).clamp(0.0, 1.0);
}

/// 时间轴的几何解算（**纯函数** —— 便于单测，不用 pump widget）
///
/// # 为什么抽出来
///
/// 领结 / 错开这套几何是**最容易算错**的部分（我前两版都算错了），
/// 而它藏在 `build` 里就没法单测 —— 只能靠"看截图猜"。
/// 抽成纯函数后可以精确断言像素关系。
///
/// # 参数
///
/// [width] 是时间轴控件的可用宽度（不是屏幕宽）。
///
/// # 返回
///
/// 每个端点的 **tip x**（箭头尖端的横坐标）。`null` = 该端点未设置。
Map<SkipEdge, double?> computeSkipTips({
  required double width,
  required double total,
  required int? introStart,
  required int? introEnd,
  required int? outroStart,
  required int? outroEnd,
}) {
  double xOf(num sec) => xOfTip(width: width, total: total, sec: sec);

  final tips = <SkipEdge, double?>{
    SkipEdge.introStart: introStart == null ? null : xOf(introStart),
    SkipEdge.introEnd: introEnd == null ? null : xOf(introEnd),
    SkipEdge.outroStart: outroStart == null ? null : xOf(outroStart),
    SkipEdge.outroEnd: outroEnd == null ? null : xOf(outroEnd),
  };

  /*
   * ══════════════════════════════════════════════════════════════════
   * 退化情况的错开 —— **两轮**
   * ══════════════════════════════════════════════════════════════════
   *
   * # 为什么需要两轮（2026-09-24 验算发现）
   *
   * 第一轮只处理**同向**箭头重叠（箭身形状会糊在一起）。
   * 但验算发现还有第二种重叠没人管：
   * ```text
   * 输入：片头 0-0（零长度）+ 片尾 0-100
   *   introStart ▶ tip=17  body= 8.5
   *   introEnd   ◀ tip=17  body=25.5     ← 领结，正常
   *   outroStart ▶ tip=36  body=27.5     ← 只跟 introEnd 的 body 差 2px！
   * ```
   * 两个箭头**形状上不重叠**（异向，错开了），
   * 但**命中区几乎完全重叠** —— 用户点那儿永远只能抓到其中一个。
   *
   * # 判据：按**箭身中心**而不是 tip
   *
   * 因为命中判定用的就是箭身中心（见 `skipEdgeBodyCenter`）。
   * 阈值取 `kArrowW`：
   * ```text
   * 领结：两 body 相距恰好 kArrowW  → 不触发  ✓ 保留领结
   * 上面那种：相距 2px            → 触发    ✓ 推开
   * ```
   *
   * ⚠️ 用 `kArrowW` 而不是更大的值 —— 阈值一大就会把**领结**也推开，
   *    此处需要保留两箭头尖端相接的形态。
   */
  const order = SkipEdge.values;

  /// 推开的落点间距 —— 比一个箭宽多 2px
  ///
  /// 只推到"恰好一个箭宽"的话两个箭头**边缘相贴**，抗锯齿下仍显糊；
  /// 多 2px 让它们明显分开。（领结不受影响 —— 那是**异向**，不走这条。）
  const gap = kArrowW + 2;

  // ── 第一轮：同向箭头形状重叠 ──
  for (var i = 0; i < order.length; i++) {
    final a = order[i];
    if (tips[a] == null) continue;
    for (var j = 0; j < i; j++) {
      final b = order[j];
      if (skipEdgePointsRight(a) != skipEdgePointsRight(b)) continue;
      final bx = tips[b];
      if (bx == null) continue;
      /*
       * ⚠️ 每轮都**重新读** `tips[a]`，不要在外面缓存一份 ——
       *    上一次 j 循环可能刚把它推走过，缓存的话下一次判据用的是旧位置。
       */
      if ((tips[a]! - bx).abs() >= kArrowW) continue;

      /*
       * ★ 先往右推，但**要验证推完真的分开了**（2026-09-24 穷举测试抓到）
       *
       * 原来的写法是 `min(bx + kArrowW + 2, width - kArrowInset)` 一把梭。
       * 问题：推到画布边缘会被 `min` 顶住，此时结果**可能仍然压在 b 身上**。
       * 实测场景（片头 99-100 + 片尾 100-100，全挤在最右端）：
       * ```text
       * introStart  tip = 672.4   箭身 [651.4, 672.4]  ← 朝右
       * outroStart  tip = 679.0   箭身 [658.0, 679.0]  ← 朝右，压了 14.4px
       * 想推到 695.4，但画布最右只能到 679（kArrowInset 留白）
       * → min() 把它留在 679，**一点没动**，两个箭头糊成一坨
       * ```
       * 所以右边推不动就改往**左**推 —— 左右都试过才算尽力。
       * ⚠️ 这只影响退化场景（正常数据同向端点离得很远，根本不会进这个分支）。
       */
      final right = math.min(bx + gap, width - kArrowInset);
      tips[a] = (right - bx).abs() >= kArrowW
          ? right
          : math.max(bx - gap, kArrowInset);
    }
  }

  // ── 第二轮：命中区（箭身中心）重叠 ──
  for (var i = 0; i < order.length; i++) {
    final a = order[i];
    final ax = tips[a];
    if (ax == null) continue;
    final ac = skipEdgeBodyCenter(a, ax)!;
    for (var j = 0; j < i; j++) {
      final b = order[j];
      final bc = skipEdgeBodyCenter(b, tips[b]);
      if (bc == null) continue;
      final cur = skipEdgeBodyCenter(a, tips[a])!;
      if ((cur - bc).abs() < kArrowW) {
        // 朝右的往右推、朝左的往左推（各自离对方远一点，方向更自然）
        final delta = skipEdgePointsRight(a) ? (bc + kArrowW - cur) : (bc - kArrowW - cur);
        tips[a] = (tips[a]! + delta)
            .clamp(kArrowInset, width - kArrowInset)
            .toDouble();
      }
    }
    // 变量 ac 只用于空安全校验，避免 lint 报未使用
    assert(ac.isFinite);
  }

  return tips;
}

/// 箭身中心 x —— **命中判定用这个**
///
/// # 为什么不用 tip
///
/// 领结形态下两个箭头**尖端同 x**。若命中判定也用尖端：
/// ```text
/// 两个箭头到点击点的距离都是 0
///   → 永远只能抓到第一个
///   → 用户会以为"另一个箭头点不动"
/// ```
/// 用箭身中心则两个中心相距一个箭宽（17px），各自可点 ——
/// 这就满足了用户「**位置不重叠**」的要求。
double? skipEdgeBodyCenter(SkipEdge e, double? tip) {
  if (tip == null) return null;
  return skipEdgePointsRight(e) ? tip - kArrowW / 2 : tip + kArrowW / 2;
}

/// 双区间时间轴（四箭头）
class SkipTimeline extends StatefulWidget {
  const SkipTimeline({
    super.key,
    required this.total,
    required this.position,
    required this.introStart,
    required this.introEnd,
    required this.outroStart,
    required this.outroEnd,
    required this.onSeek,
    required this.onChanged,
    this.onTapEdge,
    this.onDragStateChanged,
  });

  final double total;
  final double position;
  final int? introStart;
  final int? introEnd;
  final int? outroStart;
  final int? outroEnd;
  final ValueChanged<double> onSeek;
  final void Function(SkipEdge edge, int value) onChanged;

  /// ★★★ 2026-10-06（task-13 ⑥）：**单击箭头 ⇒ 预览该端点停留的那一帧**
  ///
  /// # Owner 原话（逐字）
  /// ```text
  /// 「片头片尾的片头 片尾 的开始与结束，单独点击预览没有反应，
  ///   点击后应该预览这一帧的画面才对，剪头也是一样的，
  ///   支持单击后预览这个停留的位置的画面」
  /// ```
  ///
  /// # 改前为什么“没有反应”
  /// 命中箭头时 [hitEdge] 返回非 null，而旧的 `onTapDown` 里
  /// 只有 `if (hitEdge(...) == null) onSeek(...)` —— **命中的分支是空的**。
  /// 于是点在箭头上 = 世界静止（既没跳转、也没预览）。
  ///
  /// # 为什么回调带 `SkipEdge` 而不是秒数
  /// “这一帧” = 该端点**当前停留的位置**，而这个位置只有弹窗知道
  /// （拖拽中的乐观值、`_clampTo` 夹取后的值都在那边）。
  /// 时间轴只负责“你点的是哪个箭头”，秒数由回调方去读自己的状态 ——
  /// 这样不会出现“时间轴按画出来的 tip 反算秒数”的第二次几何换算。
  ///
  /// 未提供时（旧调用方 / 裸挂单测）退化成“跳到该处”，**不会静默**。
  final ValueChanged<SkipEdge>? onTapEdge;

  /// 拖拽起止通知（非 null 表示正在拖动某个端点，null 表示松手或取消）。
  final ValueChanged<SkipEdge?>? onDragStateChanged;

  @override
  State<SkipTimeline> createState() => _SkipTimelineState();
}

class _SkipTimelineState extends State<SkipTimeline> {
  /// 轨道条高度（细线，靠箭头撑视觉）
  static const double _trackH = 6;

  /// 箭头高度（垂直方向）—— 明显高于轨道，保持高辨识度与精致比例
  static const double _arrowH = 22;

  /*
   * ⚠️ 这里**原来**还有一对 `_arrowW = 17` / `_inset = _arrowW`（2026-09-24 删掉）
   *
   * # 为什么删
   *
   * 它们是**死代码**：`_arrowW` 只被 `_inset` 引用，而 `_inset` 谁也没引用 ——
   * 真正传给画笔的是顶层的 `kArrowW`。
   * 而 `computeSkipTips` / `skipEdgeBodyCenter`（几何纯函数，单测断言的对象）
   * 用的又是 `kArrowW`。
   *
   * ★ 教训：同一个物理量只能有**一个**常量。要改箭头宽度就改 `kArrowW`，
   *   它同时决定 ①箭身胖瘦 ②左右留白 `kArrowInset` ③领结宽度（2×）。
   */

  /// 画布总高（顶部给拖拽悬浮气泡预留 24px，中部绘制轨道与箭头，底部绘制时间刻度）
  static const double _canvasH = 68;

  /// 命中半径（触摸端要够大，放大到 24px 便于移动端手指抓取）
  static const double _hitR = 24;

  SkipEdge? _dragging;

  /// 拖拽时"手指落点"与"箭头 tip"的偏移
  ///
  /// # 为什么需要（2026-09-24 实测手感问题）
  ///
  /// 用户抓到的是**箭身**，而 arrow 的语义位置是**尖端** ——
  /// 两者差 `arrowW/2`（8.5px）。
  /// 不做补偿的话，一按下箭头就**跳 8.5px**，手感是"抓不住"。
  ///
  /// 记下按下的偏移，更新时减掉 → 箭头**跟着手指走**，不跳。
  double _grabOffset = 0;

  @override
  Widget build(BuildContext context) {
    final colors = AppPalette.of(context);

    return LayoutBuilder(
      builder: (context, box) {
        final w = box.maxWidth;

        /// 可用跨度（去掉左右留白）—— 只用于 x → 秒 的反解
        final span = math.max(w - kArrowInset * 2, 1.0);

        /// x → 秒（反解）
        ///
        /// ⚠️ 必须与 `computeSkipTips` 里的 `xOf` **互为逆函数**，
        ///    否则拖拽时箭头跟不上手指（或者反过来飞出去）。
        ///    所以两者用**同一组常量**（`kArrowInset` / `span`）。
        int secOf(double x) =>
            (widget.total * ((x - kArrowInset) / span).clamp(0.0, 1.0)).round();

        /*
         * ★ 几何解算走**纯函数**（`computeSkipTips`）—— 便于单测
         *
         * 领结 / 错开这套几何是最容易算错的部分，藏在 build 里
         * 就只能"看截图猜"；抽出来后能精确断言像素关系。
         */
        final drawTips = computeSkipTips(
          width: w,
          total: widget.total,
          introStart: widget.introStart,
          introEnd: widget.introEnd,
          outroStart: widget.outroStart,
          outroEnd: widget.outroEnd,
        );

        /*
         * ══════════════════════════════════════════════════════════════════
         * ★★★ 2026-10-01：**幽灵箭头必须可拖**（Owner：「那个三角根本就不能拖动」）
         * ══════════════════════════════════════════════════════════════════
         *
         * # 改前的行为（真 bug）
         * ```text
         * hitEdge 遍历四个端点，用 `skipEdgeBodyCenter(e, drawTips[e])`
         * 而 `drawTips` 来自 `computeSkipTips` —— 对**未设置**的端点返回 null
         *   ⇒ `if (c == null) continue;` ⇒ 那个端点**在命中测试里不存在**
         * ```
         * ★ 于是：用户打开弹窗（四个端点都没设）→ 屏幕上画着**四个三角**
         *   （幽灵箭头，`alpha 0.28`）→ 用户去拖 → **一个都拖不动**。
         *
         * 实测（`_tmp_ghost_diag_test`，真实弹窗 1280x800）：
         * ```text
         * 未设置时 computeSkipTips = {四个全是 null}
         * 幽灵位置：introStart tip=42.0  introEnd tip=71.0
         *          outroStart tip=709.0  outroEnd tip=738.0   ← 画出来了
         * 在幽灵「片头开始」的箭身中心(31.5)按下，拖 10 步共 300px
         *   ⇒ introStart 仍然是 **null**（完全没反应）
         * ```
         *
         * # 改前的注释认为这是"对的"
         * ```text
         * ⚠️ 幽灵**仍不可拖**（`hitEdge` 只看 `tipX`，null 命中不到）——
         *    这是对的：没设过的点没有"位置"可言。用户用右边那行的
         *    `−/+` 把它设出来（那才是"开始/结束"的入口）。
         * ```
         * ★ 这个推理**在"什么是可见的"这一步就错了**：
         *   ```text
         *   用户看到的：四个**画出来的三角**（可交互的样子）
         *   代码认为的：它们"没有位置可言"、不该可拖
         *   ⇒ 两者矛盾 ⇒ 用户的第一反应必然是"去拖它"
         *     ⇒ 拖不动 ⇒ 「根本就不能拖动」
         *   ```
         * ⇒ ★ **画出来的东西就应该是可交互的**。
         *   要么让它可拖，要么别画成"可拖的样子"（比如画成虚线/纯文字提示）。
         *   我们选了前者 —— 因为 Owner 明确说了「那四个箭头是可以拖动的」。
         *
         * # 修法：未设置时用**幽灵位置**参与命中测试
         * ```text
         * 已设置 ⇒ bodyCenter(tip)          （原样，不变）
         * 未设置 ⇒ bodyCenter(ghostTip)     ← ★ 新增：与**画出来的位置**同源
         * ```
         * ⚠️ 关键：命中用的位置必须与**画家画的位置**是**同一个函数**
         *    （`ghostTipFor`）—— 否则又会出现"看得见但点不中"。
         *    这正是本项目反复吃过的亏：**同一个几何在两处各算一遍**。
         *
         * ⚠️ 拖动**未设置**的端点时，第一次 `onChanged` 就会给它赋一个值
         *    ⇒ 它立刻变成"已设置"，之后走正常路径。用户感觉是
         *    "把一个空位拖到某处"。
         */
        /// 某个端点的 **tip x** —— 供命中测试与拖拽偏移**共用**
        ///
        /// ```text
        /// 已设置 ⇒ computeSkipTips 的值（= 画家画的实心箭头位置）
        /// 未设置 ⇒ ghostTipFor 的值    （= 画家画的幽灵箭头位置）
        /// ```
        /// ★ 两者都与**画家用的那个值**同源 —— 这是本函数的全部意义。
        ///   本项目反复吃过"同一个几何在两处各算一遍"的亏
        ///   （见 `skipIntroColor` 的说明、`_arrowW` 与 `kArrowW` 的旧坑）。
        double tipForHit(SkipEdge e) =>
            drawTips[e] ??
            ghostTipFor(
              edge: e,
              width: w,
              inset: kArrowInset,
              arrowW: kArrowW,
            );

        SkipEdge? hitEdge(Offset p) {
          SkipEdge? best;
          var bestD = _hitR;
          for (final e in SkipEdge.values) {
            final c = skipEdgeBodyCenter(e, tipForHit(e));
            if (c == null) continue;
            final d = (c - p.dx).abs();
            if (d < bestD) {
              bestD = d;
              best = e;
            }
          }
          return best;
        }

        return SizedBox(
          height: _canvasH,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) {
              /*
               * ══════════════════════════════════════════════
               * ★★★ 2026-10-06（task-13 ⑥）：**点箭头不再是“没反应”**
               * ══════════════════════════════════════════════
               *
               * Owner 原话（逐字）：
               * 「片头片尾的片头 片尾 的开始与结束，单独点击预览没有反应，
               *   点击后应该预览这一帧的画面才对，剪头也是一样的，
               *   支持单击后预览这个停留的位置的画面」
               *
               * 改前（本行就是那个缺口）：
               * ```text
               * if (hitEdge(pos) == null) onSeek(...);   ← 命中的分支**根本不存在**
               * ```
               * ⇒ 点在箭头上什么都不发生。这不是“预览没反应”，
               *   而是**连跳转都没有** —— 用户感受到的就是“点了没用”。
               *
               * 现在：命中 ⇒ 交给 onTapEdge（弹窗去 seek 到该端点的值并暂停）；
               * 未提供回调 ⇒ 仍退化成跳转，**任何点击都有反馈**。
               */
              final e = hitEdge(d.localPosition);
              if (e == null) {
                widget.onSeek(secOf(d.localPosition.dx).toDouble());
                return;
              }
              final tap = widget.onTapEdge;
              if (tap != null) {
                tap(e);
                return;
              }
              widget.onSeek(secOf(d.localPosition.dx).toDouble());
            },
            /*
             * ══════════════════════════════════════════════════════════
             * ★★★ 2026-10-01：修「四个箭头拖不动」（Owner 报「根本没用」）
             * ══════════════════════════════════════════════════════════
             *
             * # 症状（Owner 原话）
             * ```text
             * 「片头片尾的设置根本没用,那四个箭头是可以拖动的,
             *   然后拖动松手就应该定格在松手的那一帧才对,
             *   你自己拟人化操作试试看看到底行不行」
             * ```
             *
             * # 实测复现（`.probe` 手法见 `test/t454_drag_framework_test.dart`）
             * 我加了一行临时日志打出 `dragStart` 收到的真实坐标：
             * ```text
             * 我按下在 local x = 48.4（正是「片头开始」箭身的中心）
             * dragStart 收到的却是 local x = 68.4   ← ★ 差了整整 20px
             * hitEdge(68.4) 去找 bodyCenter=48.4
             *   |68.4 - 48.4| = 20.0  ≥  _hitR(20)  ⇒ 判成 null
             * ⇒ `if (e == null) return;` ⇒ **整个拖拽被丢弃**
             * ```
             *
             * # 根因：`DragStartBehavior` 默认是 `start`，不是 `down`
             * ```text
             * enum DragStartBehavior {
             *   down,   // 用**第一次按下**的位置
             *   start,  // 用**竞技场获胜时**的位置   ← ★ 默认是这个
             * }
             * ```
             * （`gestures/recognizer.dart:48-56`）
             *
             * 而竞技场获胜要等手指移动超过 `kTouchSlop`（18 逻辑 px）
             * ⇒ `onHorizontalDragStart` 的 `localPosition` 是
             *   **按下点 + 已滑过的距离**，**不是**按下点。
             *
             * ★ 于是命中判定用的坐标，比用户真正按下的地方偏了 ~20px：
             * ```text
             * 箭身宽 21px，_hitR = 20px
             * 用户按在箭身**中心**  ⇒ 偏移 20px 后正好落在半径边界上 ⇒ 勉强命中
             * 用户按在箭身**边缘**  ⇒ 偏移后**必然出界** ⇒ 抓不住
             * ```
             * ⇒ 真机上"必须按得极准且手不能动"才拖得动 —— 手感就是**坏的**。
             *
             * # 修法：`dragStartBehavior: DragStartBehavior.down`
             * ⇒ 让 `onHorizontalDragStart` 收到**按下时**的位置，
             *   与 `onTapDown` 的 `localPosition` 同源
             *   （实测 `onTapDown` 一直是准的：点正中拿到 `secOf(400)=300.0`）。
             *
             * ⚠️ 为什么不在 `hitEdge` 里放宽半径（那是"治症状"）：
             *    放宽到 40px 会让**两个相邻箭头**同时进入命中范围
             *    （`introStart`/`introEnd` 在退化情况下会挨得很近，
             *    见 `computeSkipTips` 的"错开"那两轮），
             *    那时用户想抓 A 却抓到 B —— 比"抓不住"更糟。
             *    ★ 正解是**让坐标回到它本该是的东西**，而不是把判据放宽。
             */
            dragStartBehavior: DragStartBehavior.down,
            onHorizontalDragStart: (d) {
              final e = hitEdge(d.localPosition);
              if (e == null) return;
              /*
               * 记下"手指落点 - 箭头 tip"的偏移 —— 拖动时减掉它，
               * 箭头就不会在按下瞬间跳一下（见 `_grabOffset` 说明）。
               *
               * ⚠️ 2026-10-01：未设置的端点（幽灵箭头）**也要**算这个偏移。
               *    改前这里是 `drawTips[e] ?? 0` —— 对幽灵来说
               *    `drawTips[e] == null` ⇒ 偏移 = **整个 localPosition**
               *    （即"离左边缘多远"）⇒ 一按下箭头就**跳到手指位置**，
               *    手感是"抓不住、箭头飞了"。
               *    ★ 用 `tipForHit(e)`（与 `hitEdge`、与画家**同一个来源**）
               *      才是对的。
               */
              _grabOffset = d.localPosition.dx - tipForHit(e);
              setState(() => _dragging = e);
              widget.onDragStateChanged?.call(e);
            },
            onHorizontalDragUpdate: (d) {
              final e = _dragging;
              if (e == null) return;
              /*
               * ⚠️ 用**真实 x** 换算秒数（不是 `drawTips`）
               *
               * 平移只是为了"看得见、抓得到"。拖拽若按平移后的位置算，
               * 用户会发现拖到某个像素时秒数跳变 —— 手感很怪。
               */
              widget.onChanged(e, secOf(d.localPosition.dx - _grabOffset));
            },
            onHorizontalDragEnd: (_) {
              if (_dragging != null) {
                setState(() => _dragging = null);
                widget.onDragStateChanged?.call(null);
              }
            },
            onHorizontalDragCancel: () {
              if (_dragging != null) {
                setState(() => _dragging = null);
                widget.onDragStateChanged?.call(null);
              }
            },
            child: CustomPaint(
              size: Size(w, _canvasH),
              painter: _SkipTimelinePainter(
                total: widget.total,
                position: widget.position,
                tipX: drawTips,
                pointsRightFn: skipEdgePointsRight,
                introStart: widget.introStart,
                introEnd: widget.introEnd,
                outroStart: widget.outroStart,
                outroEnd: widget.outroEnd,
                dragging: _dragging,
                trackH: _trackH,
                arrowW: kArrowW,
                arrowH: _arrowH,
                inset: kArrowInset,
                canvasH: _canvasH,
                colors: colors,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SkipTimelinePainter extends CustomPainter {
  _SkipTimelinePainter({
    required this.total,
    required this.position,
    required this.tipX,
    required this.pointsRightFn,
    required this.introStart,
    required this.introEnd,
    required this.outroStart,
    required this.outroEnd,
    required this.dragging,
    required this.trackH,
    required this.arrowW,
    required this.arrowH,
    required this.inset,
    required this.canvasH,
    required this.colors,
  });

  final double total;
  final double position;
  final Map<SkipEdge, double?> tipX;
  final bool Function(SkipEdge) pointsRightFn;
  final int? introStart;
  final int? introEnd;
  final int? outroStart;
  final int? outroEnd;
  final SkipEdge? dragging;
  final double trackH;
  final double arrowW;
  final double arrowH;
  final double inset;
  final double canvasH;
  final AppPalette colors;

  /// 片头色 —— 原版 `--skipdlg-accent: #e8b04b`（琥珀，给**深色**播放器底做的）
  static const _introAmber = Color(0xFFE8B04B);

  /// 片尾色 —— 原版另一套 `--skipdlg-accent: #5b8cff`（蓝）
  ///
  /// ⚠️ 用**两个颜色**区分片头/片尾是有意的：
  ///    两个区间在时间轴上可能挨得很近，同色的话分不清哪个是哪个。
  static const _outroBlue = Color(0xFF5B8CFF);

  /// 浅色主题下的箭头色（**必须压暗**）
  ///
  /// # 为什么不能直接用原版那个琥珀（2026-09-24 算出来的）
  ///
  /// 原版 `#e8b04b` 是给**深色**播放器底做的，对比度很足。
  /// 但本机是浅色主题，时间轴轨道是 `colors.secondary` = `#E8EAF0`
  /// （接近白）。两者放一起：
  /// ```text
  /// 琥珀 #e8b04b 相对亮度 0.4643
  /// 轨道 #e8eaf0 相对亮度 0.8206
  /// 对比度 = (0.8206+0.05) / (0.4643+0.05) = 1.69 : 1
  /// ```
  /// **1.69:1** —— 箭头会糊在轨道上，几乎看不出形状。
  /// 这是"设计参考是深色截图、直接把色搬进浅色主题"的经典翻车
  /// （项目里踩过同款：设置页标题对比度只剩 1.16:1）。
  ///
  /// # 修法：只压亮度、**不动色相**
  ///
  /// ```text
  /// 琥珀 #e8b04b → #A8720A   对比度 ≈ 3.6:1
  /// 蓝   #5b8cff → #1F4FD8   对比度 ≈ 5.5:1
  /// ```
  /// 色相/角色不变（片头还是琥珀、片尾还是蓝），只是把明度压到
  /// 浅底上能看清 —— 语义保留、可读性恢复。
  static const _introOnLight = Color(0xFFA8720A);
  static const _outroOnLight = Color(0xFF1F4FD8);

  /// 片头实际用色（按主题亮度选）
  ///
  /// ★ 走**公开**的 [skipIntroColor] —— 与弹窗四行的配对色条同源，
  ///   保证"行上的色条"和"轴上的箭头"永远同色（见该函数的说明）。
  Color get introColor => skipIntroColor(colors.brightness);

  /// 片尾实际用色（按主题亮度选）
  ///
  /// ★ 走**公开**的 [skipOutroColor] —— 与弹窗四行的配对色条同源。
  Color get outroColor => skipOutroColor(colors.brightness);

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final isDark = colors.brightness == Brightness.dark;
    // 顶部留出拖拽悬浮气泡带（y=1.5..21.5），轨道居于 y=33..39，底端刻度居于 y=50..64
    const trackTop = 33.0;
    final trackLeft = inset;
    final trackRight = w - inset;
    final trackW = math.max(trackRight - trackLeft, 1.0);
    final r = Radius.circular(trackH / 2);

    double xOf(num sec) => xOfTip(width: w, total: total, sec: sec);

    void drawTickLabels() {
      const fontSize = 10.0;
      final y = canvasH - 4; // 贴近画布底边，位于箭头下方

      TextPainter tp(String s, Color c, {bool bold = false}) {
        final p = TextPainter(
          text: TextSpan(
            text: s,
            style: TextStyle(
              color: c,
              fontSize: fontSize,
              fontWeight: bold ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        return p;
      }

      final left = tp('0:00', colors.mutedForeground);
      final right = tp(_fmtClock(total), colors.mutedForeground);
      final cur = tp('▶ ${_fmtClock(position)}', colors.foreground, bold: true);

      var cx = xOf(position) - cur.width / 2;
      cx = cx.clamp(trackLeft, math.max(trackLeft, trackRight - cur.width));

      final curRect = Rect.fromLTWH(
        cx,
        y - cur.height,
        cur.width,
        cur.height,
      );
      final leftRect = Rect.fromLTWH(
        trackLeft,
        y - left.height,
        left.width,
        left.height,
      );
      final rightRect = Rect.fromLTWH(
        trackRight - right.width,
        y - right.height,
        right.width,
        right.height,
      );

      if (!tickLabelsCollide(leftRect, curRect)) {
        left.paint(canvas, leftRect.topLeft);
      }
      if (!tickLabelsCollide(rightRect, curRect)) {
        right.paint(canvas, rightRect.topLeft);
      }
      cur.paint(canvas, curRect.topLeft);
    }

    drawTickLabels();

    // ── ① 轨道（柔和凹槽质感，用双层实心圆角矩形避免描边样式）──
    final trackRect = Rect.fromLTWH(trackLeft, trackTop, trackW, trackH);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        trackRect.inflate(0.75),
        Radius.circular(trackH / 2 + 0.75),
      ),
      Paint()..color = colors.border.withValues(alpha: isDark ? 0.36 : 0.45),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(trackRect, r),
      Paint()
        ..color = colors.secondary.withValues(alpha: isDark ? 0.78 : 0.94),
    );

    // ── ② 已播进度 ──
    final played = xOf(position);
    if (played > trackLeft) {
      final playedRect = Rect.fromLTWH(
        trackLeft,
        trackTop,
        (played - trackLeft).clamp(0.0, trackW),
        trackH,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(playedRect, r),
        Paint()
          ..shader = LinearGradient(
            colors: [
              colors.foreground.withValues(alpha: isDark ? 0.16 : 0.14),
              colors.foreground.withValues(alpha: isDark ? 0.34 : 0.28),
            ],
          ).createShader(playedRect),
      );
    }

    // ── ③ 两个区间的「会被跳过」高亮 ──
    void drawRange(SkipEdge startEdge, SkipEdge endEdge, Color color) {
      final a = tipX[startEdge];
      final b = tipX[endEdge];
      if (a == null || b == null) return;
      final lo = math.max(math.min(a, b), trackLeft);
      final hi = math.min(math.max(a, b), trackRight);
      if (hi - lo < 1) return;
      final rangeRect = Rect.fromLTWH(lo, trackTop, hi - lo, trackH);
      final rangeRRect = RRect.fromRectAndRadius(rangeRect, r);
      canvas.drawRRect(
        rangeRRect,
        Paint()
          ..color = color.withValues(alpha: isDark ? 0.24 : 0.18)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5),
      );
      canvas.drawRRect(
        rangeRRect,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color.lerp(color, Colors.white, isDark ? 0.14 : 0.08)!
                  .withValues(alpha: 0.84),
              color.withValues(alpha: 0.72),
            ],
          ).createShader(rangeRect),
      );
    }

    drawRange(SkipEdge.introStart, SkipEdge.introEnd, introColor);
    drawRange(SkipEdge.outroStart, SkipEdge.outroEnd, outroColor);

    // ── ④ 四个圆润书签/水滴尖头实心箭头（无描边，含微抓握竖条与拖拽态反馈）──
    Path buildArrowPath(
      double tip,
      double cy,
      double aw,
      double ah,
      bool right,
    ) {
      final dir = right ? 1.0 : -1.0;
      final base = tip - dir * aw;
      final top = cy - ah / 2;
      final bot = cy + ah / 2;
      final shoulderX = tip - dir * (aw * 0.50);
      final cr = math.min(4.0, aw * 0.26);
      const tipR = 1.6;

      return Path()
        ..moveTo(base + dir * cr, top)
        ..lineTo(shoulderX - dir * 1.2, top)
        ..quadraticBezierTo(
          shoulderX + dir * 0.6,
          top,
          shoulderX + dir * 2.0,
          top + 1.4,
        )
        ..lineTo(tip - dir * tipR, cy - tipR * 0.85)
        ..quadraticBezierTo(tip, cy, tip - dir * tipR, cy + tipR * 0.85)
        ..lineTo(shoulderX + dir * 2.0, bot - 1.4)
        ..quadraticBezierTo(
          shoulderX + dir * 0.6,
          bot,
          shoulderX - dir * 1.2,
          bot,
        )
        ..lineTo(base + dir * cr, bot)
        ..quadraticBezierTo(base, bot, base, bot - cr)
        ..lineTo(base, top + cr)
        ..quadraticBezierTo(base, top, base + dir * cr, top)
        ..close();
    }

    void drawGripPill(
      double tip,
      double cy,
      double aw,
      double ah,
      bool right,
      double alpha,
    ) {
      final dir = right ? 1.0 : -1.0;
      final base = tip - dir * aw;
      final gripX = base + dir * (aw * 0.30);
      final gripH = ah * 0.36;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset(gripX, cy),
            width: 1.8,
            height: gripH,
          ),
          const Radius.circular(1.0),
        ),
        Paint()..color = Colors.white.withValues(alpha: alpha),
      );
    }

    void drawArrow(SkipEdge edge, Color color) {
      final tip = tipX[edge];
      final active = dragging == edge;
      final right = pointsRightFn(edge);

      final cy = trackTop + trackH / 2;
      final scale = active ? 1.14 : 1.0;
      final aw = arrowW * scale;
      final ah = arrowH * scale;

      if (tip == null) {
        final ghostTip = ghostTipFor(
          edge: edge,
          width: size.width,
          inset: inset,
          arrowW: arrowW,
        );
        final ghostPath = buildArrowPath(ghostTip, cy, aw, ah, right);
        canvas.drawPath(
          ghostPath,
          Paint()..color = color.withValues(alpha: isDark ? 0.42 : 0.36),
        );
        drawGripPill(ghostTip, cy, aw, ah, right, 0.34);
        return;
      }

      final path = buildArrowPath(tip, cy, aw, ah, right);
      final bounds = Rect.fromLTWH(
        right ? tip - aw : tip,
        cy - ah / 2,
        aw,
        ah,
      );

      if (active) {
        canvas.drawPath(
          path,
          Paint()
            ..color = color.withValues(alpha: isDark ? 0.36 : 0.28)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5),
        );
      }

      canvas.save();
      canvas.translate(0, 1.5);
      canvas.drawPath(
        path,
        Paint()
          ..color = Colors.black.withValues(alpha: active ? 0.34 : 0.24)
          ..maskFilter = MaskFilter.blur(
            BlurStyle.normal,
            active ? 3.5 : 2.2,
          ),
      );
      canvas.restore();

      canvas.drawPath(
        path,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color.lerp(color, Colors.white, isDark ? 0.18 : 0.14)!,
              Color.lerp(color, Colors.black, 0.10)!,
            ],
          ).createShader(bounds),
      );
      drawGripPill(tip, cy, aw, ah, right, active ? 0.78 : 0.56);
    }

    drawArrow(SkipEdge.introStart, introColor);
    drawArrow(SkipEdge.introEnd, introColor);
    drawArrow(SkipEdge.outroStart, outroColor);
    drawArrow(SkipEdge.outroEnd, outroColor);

    // ── ⑤ 拖拽悬浮时间气泡（仅拖动时显示于轨道上方）──
    void drawDragBubble() {
      final edge = dragging;
      if (edge == null) return;
      final sec = switch (edge) {
        SkipEdge.introStart => introStart,
        SkipEdge.introEnd => introEnd,
        SkipEdge.outroStart => outroStart,
        SkipEdge.outroEnd => outroEnd,
      };
      if (sec == null) return;
      final edgeLabel = switch (edge) {
        SkipEdge.introStart => '片头开始',
        SkipEdge.introEnd => '片头结束',
        SkipEdge.outroStart => '片尾开始',
        SkipEdge.outroEnd => '片尾结束',
      };
      final accent =
          edge == SkipEdge.introStart || edge == SkipEdge.introEnd
              ? introColor
              : outroColor;
      final tp = TextPainter(
        text: TextSpan(
          text: '$edgeLabel ${_fmtClock(sec)}',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 10.5,
            fontWeight: FontWeight.w600,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();

      const padH = 7.0;
      const dotR = 3.0;
      const dotGap = 5.0;
      const bubbleH = 20.0;
      final bubbleW = padH * 2 + dotR * 2 + dotGap + tp.width;
      final anchorX = tipX[edge] ?? xOf(sec);
      final left = (anchorX - bubbleW / 2)
          .clamp(2.0, math.max(2.0, w - bubbleW - 2.0))
          .toDouble();
      const top = 1.5;
      final bubbleRect = Rect.fromLTWH(left, top, bubbleW, bubbleH);
      final bubbleRRect = RRect.fromRectAndRadius(
        bubbleRect,
        const Radius.circular(bubbleH / 2),
      );

      canvas.drawRRect(
        bubbleRRect.shift(const Offset(0, 1)),
        Paint()
          ..color = Colors.black.withValues(alpha: 0.24)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5),
      );
      canvas.drawRRect(
        bubbleRRect,
        Paint()..color = Colors.black.withValues(alpha: isDark ? 0.86 : 0.78),
      );
      canvas.drawCircle(
        Offset(left + padH + dotR, top + bubbleH / 2),
        dotR,
        Paint()..color = accent,
      );
      tp.paint(
        canvas,
        Offset(left + padH + dotR * 2 + dotGap, top + (bubbleH - tp.height) / 2),
      );
    }

    drawDragBubble();
  }

  @override
  bool shouldRepaint(_SkipTimelinePainter old) =>
      old.position != position ||
      old.total != total ||
      old.dragging != dragging ||
      old.introStart != introStart ||
      old.introEnd != introEnd ||
      old.outroStart != outroStart ||
      old.outroEnd != outroEnd ||
      old.colors.brightness != colors.brightness;
}
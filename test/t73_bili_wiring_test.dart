// ═══════════════════════════════════════════════════════════════════════
//  task-31 ④：哔哩哔哩弹幕面板的**接线**（宿主侧 = player_page.dart）
// ═══════════════════════════════════════════════════════════════════════
//
// 面板本体（渲染 / 按钮启用态 / 八个回调）已经在 `test/t70_bili_danmaku_test.dart`
// 里测过了（76 用例）。**这个文件只守「接进去了没有」**：
//
// ```text
// ① 四条「必须一起改」的规则（施工单 §3.2）
//    漏一处就是一个真实 bug，而它们全在 player_page.dart 里 ——
//    挂真 PlayerPage 要 libmpv，flutter_tester 会崩 ⇒ 只能源码级判据
// ② 起播取弹幕的优先级（绑了 B 站 ⇒ 不发 dandanplay 的请求）
// ③ 入口（弹幕面板里那枚「外部弹幕…」）
// ④ 自动刷新（切集 / 集列表被换掉）
// ⑤ 面板真渲染 + 真点击（宿主回调记账）
// ```
//
// ★ 本文件**不发一个网络包**：
//   · 源码级判据只读文件；
//   · 行为判据用 `_NoNetApi`（父类持有「一用就抛」的 HttpClient）。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:material_ui/material_ui.dart';

import 'package:sourin_spike/core/bili/bili_api.dart';
import 'package:sourin_spike/core/bili/bili_auto_update.dart';
import 'package:sourin_spike/core/bili/bili_bind.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/widgets/danmaku_settings_dialog.dart';

// ══════════════════════════════════════════════════════════════════════
//  源码级判据的底座（stripComments 逐字照抄 `player_capability_test.dart:61-110`）
// ══════════════════════════════════════════════════════════════════════

/// 剥掉 `//` 行注释、`///` 文档注释、`/* */` 块注释（保留字符串字面量）。
///
/// ⚠️ 必须剥：本仓踩过 5 次「把注释文本写进判据 ⇒ 永远找不到 ⇒ 假红」，
///    而 player_page.dart 的注释里**正写着** `if (_biliSheetOpen)` 这类片段。
String stripComments(String src) {
  final out = StringBuffer();
  var i = 0;
  String? quote;
  while (i < src.length) {
    final c = src[i];
    if (quote != null) {
      out.write(c);
      if (c == r'\' && i + 1 < src.length) {
        out.write(src[i + 1]);
        i += 2;
        continue;
      }
      if (c == quote) quote = null;
      i++;
      continue;
    }
    if (c == "'" || c == '"') {
      quote = c;
      out.write(c);
      i++;
      continue;
    }
    if (c == '/' && i + 1 < src.length && src[i + 1] == '/') {
      while (i < src.length && src[i] != '\n') {
        i++;
      }
      continue;
    }
    if (c == '/' && i + 1 < src.length && src[i + 1] == '*') {
      i += 2;
      while (i + 1 < src.length && !(src[i] == '*' && src[i + 1] == '/')) {
        i++;
      }
      i += 2;
      continue;
    }
    out.write(c);
    i++;
  }
  return out.toString();
}

const String _pagePath = 'lib/ui/player_page.dart';
const String _dialogPath = 'lib/ui/widgets/danmaku_settings_dialog.dart';

final String _page = stripComments(File(_pagePath).readAsStringSync());
final String _dialog = stripComments(File(_dialogPath).readAsStringSync());

/// 取「从 [start] 这个成员开头，到**下一个同级成员开头**」的切片。
///
/// ★ 2026-10-18（task-66）：替代 `substring(i0, i0 + 2600)` 那种字符数魔数。
///   魔数窗口会因为"函数里加了几行注释"而假红（本次实测被咬到），
///   而这个切片边界由代码结构决定，与字符数无关。
String _memberSlice(String src, int start) {
  final rest = src.substring(start + 1);
  final m = RegExp(
    r'\n  (?:Future<[^\n]*?>|void|bool|int|String|double|Widget|List<[^\n]*?>) _?[A-Za-z]',
  ).firstMatch(rest);
  return m == null ? src.substring(start) : src.substring(start, start + 1 + m.start);
}

/// 断言 `needle` 在 `src` 里**恰好**出现 [want] 次，并返回首次下标。
int indexOfExactly(String src, String needle, {int want = 1, String? why}) {
  final hits = <int>[];
  var from = 0;
  while (true) {
    final i = src.indexOf(needle, from);
    if (i < 0) break;
    hits.add(i);
    from = i + needle.length;
  }
  expect(hits.length, want,
      reason: why ?? '「$needle」应恰好出现 $want 次，实测 ${hits.length} 次');
  return hits.isEmpty ? -1 : hits.first;
}

/// 取 `bool get _anySheetOpen =>` 的正文（到第一个 `;`）。
String _anySheetBody() {
  // ignore: unused_element_parameter
  final gi = _page.indexOf('bool get _anySheetOpen =>');
  expect(gi, greaterThan(0), reason: '★ 找不到 getter ⇒ 文件结构变了');
  return _page.substring(gi, _page.indexOf(';', gi));
}

// ══════════════════════════════════════════════════════════════════════
//  行为判据的替身
// ══════════════════════════════════════════════════════════════════════

/// 任何成员被用到就抛 —— 走到这里就是测试写错了。
class _NoNetClient implements HttpClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
        '单测里不许用真 HttpClient（成员：${invocation.memberName}）',
      );
}

/// 记账用的假 API：只覆盖 `resolveShortLink` / `videoInfo` / `danmaku`。
class _NoNetApi extends BiliApi {
  _NoNetApi() : super(client: _NoNetClient());

  /// 一共被调用了几次（垃圾输入那条要求它是 **0**）。
  int calls = 0;

  @override
  Future<BiliRef> resolveShortLink(BiliRef ref) async {
    calls++;
    return ref;
  }

  @override
  Future<BiliVideoInfo> videoInfo(BiliRef ref) async {
    calls++;
    return const BiliVideoInfo(bvid: 'BV1GJ411x7h7', aid: 1, title: 'x');
  }

  @override
  Future<List<DanmakuComment>> danmaku(int cid) async {
    calls++;
    return const <DanmakuComment>[];
  }
}

/// 面板夹具（`DanmakuSettingsDialog` 的根节点是 `Positioned.fill` ⇒ 必须套 Stack）。
Widget _host(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(body: Stack(children: <Widget>[child])),
    );

DanmakuSettingsState _settingsState() => const DanmakuSettingsState(
      enabled: true,
      appId: 'a',
      appSecret: 'b',
      fontScale: 1.0,
      opacity: 1.0,
      speed: 8.0,
      area: 1.0,
    );

DanmakuSettingsDialog _danmakuDialog({VoidCallback? onOpenBili}) =>
    DanmakuSettingsDialog(
      state: _settingsState(),
      onSetEnabled: (_) {},
      onSetFontScale: (_) {},
      onSetOpacity: (_) {},
      onSetSpeed: (_) {},
      onSetArea: (_) {},
      onReload: () {},
      onClose: () {},
      onOpenBili: onOpenBili,
    );

void main() {  // ═══════════════════════════════════════════════════════════════════
  //  1. 四条「必须一起改」（施工单 §3.2）—— 漏一处就是一个真 bug
  // ═══════════════════════════════════════════════════════════════════

  group('1. 四条一致性规则', () {
    test('① _anySheetOpen 列全（含两个新面板）', () {
      final body = _anySheetBody();
      for (final name in const [
        '_episodeSheetOpen',
        '_settingsOpen',
        '_streamSheetOpen',
        '_hintsOpen',
        '_liveChannelsOpen',
        '_danmakuSheetOpen',
        '_zoomOpen',
        '_biliSheetOpen',
        '_subtitlePanelOpen',
      ]) {
        expect(body.contains(name), isTrue,
            reason: '★★ _anySheetOpen 漏了 $name ⇒ 会出现「面板开着按 Enter 却全屏了」');
      }
      expect(_page.contains('!widget.isTv && !_anySheetOpen'), isTrue);
    });

    test('② 控制条可见性排除了两个新面板（窗口内，距 600 上限有余量）', () {
      /*
       * ⚠️ 判据与 t57_sheet_scrim_geometry_test.dart 同款：
       *    往回 600 字符找 _BottomBar( 前面那个 if ( 。
       *    这里额外断言「条件块没被撑爆」—— 加项加过头会让 t57 的窗口
       *    够不到 if ( （那时 t57 会红，但报错信息很难看出是这里撑的）。
       */
      final i = _page.indexOf('_BottomBar(');
      expect(i, greaterThan(0));
      /*
       * ★★★ T27-13（Owner 第 3 / 5 条）：11 项门控已收拢进唯一真源
       *   `_chromeVisible`，底栏渲染点写 `if (_chromeVisible)`。
       *   ⇒ 「往回 600 字符找 if (」的启发式不适用了；判据的实质不变
       *     （控制条门控必须排除这些面板 flag），断言对象搬到唯一真源上。
       */
      /*
       * ★★★ 2026-10-18（N11 ddb0794 之后修判据）：原来的断言是
       *
       * ```text
       * expect(_page.contains('if (!_chromeVisible && !keepForFade) {'), isTrue, ...)
       * ```
       *
       * **已过时**：N11 把 `keepForFade` 这个中间变量**按设计删掉了**
       * （职责被 `_bottomOccupied` + ListenableBuilder 吸收，
       *  见 player_page.dart:15380-15400 的长注释）。
       * 实测 `grep -c "if (!_chromeVisible && !keepForFade) {"` ⇒ 0，
       * 唯一出现处是注释。
       *
       * ⇒ 照 `t27_w13_chrome_ssot_test.dart:216-228` 的正确范本改成两条：
       *   ① 反向断言：**不许**用 `_chromeVisible` 决定要不要卸下底栏
       *      （否则就是第二个真源 ⇒ 分裂复发，那才是真缺陷）
       *   ② 实质断言：只在占据态才卸下
       * 这样守的是**安全属性**，实现再换写法也不红。
       */
      expect(
        RegExp(r'if\s*\(\s*!\s*_chromeVisible').hasMatch(_page),
        isFalse,
        reason: '★★ 不许用 `_chromeVisible` 决定要不要**卸下**底栏。'
            '底栏显隐的真源是 `_bottomFade`，`_chromeVisible` 若又当装卸判据 '
            '⇒ 就是第二个真源 ⇒ 分裂复发。',
      );
      expect(_page.contains('if (_bottomOccupied) {'), isTrue,
          reason: '★★ 底栏**只在占据态**才卸下。'
              '占据态那块归占据者 —— 留在树里会叠字 + 抢点击。');
      final ci = _page.indexOf('bool get _chromeVisible =>');
      expect(ci, greaterThan(0),
          reason: '★ 找不到唯一真源 `_chromeVisible` ⇒ 控制条门控结构变了');
      final cond = _page.substring(ci, _page.indexOf(';', ci));
      for (final flag in const [
        '_episodeSheetOpen',
        '_streamSheetOpen',
        '_settingsOpen',
        '_danmakuSheetOpen',
        '_liveChannelsOpen',
        '_biliSheetOpen',
        '_subtitlePanelOpen',
      ]) {
        expect(cond.contains('!$flag'), isTrue,
            reason: '★★ 唯一真源漏了 !$flag ⇒ 该面板开着时控制条仍然画着，'
                '而面板自身的有色区域（ColoredBox = HitTestBehavior.opaque）会吸收点击');
      }
    });

    test('③ Esc 链：两个新面板排在设置面板之前，且没把窗口撑破', () {
      /*
       * 两条既有断言共用这个窗口：
       *   · player_capability_test 要 _settingsOpen 在 _episodeSheetOpen 之前
       *   · t78_video_zoom_hwdec_test 要 _settingsOpen < _zoomOpen < _episodeSheetOpen
       * 它们都只看 **Esc 分支之后 700 字符**。
       *
       * ★ 本仓踩过：_episodeSheetOpen 实测被推到 684 —— 只剩 16 字符余量。
       *   所以这里显式断言「所有既有分支都还在 700 以内」，
       *   把「谁把窗口撑破了」的定位成本从「去读别人的测试」降到「读这条报错」。
       */
      final i = _page.indexOf('if (k == LogicalKeyboardKey.escape ||');
      expect(i, greaterThan(0));
      /*
       * ★ 2026-10-24（总计划第 12 项）：原来用**固定 700 字符窗口**取 Esc 分支，
       *   第 12 项新增了 `else if (_danmakuSearchOpen)` 分支，把
       *   `_episodeSheetOpen` 挤出 700 窗口 ⇒ indexOf 返回 -1 ⇒ 本测试误红。
       *   **生产分支次序本身是对的**（实测：search 13947 < danmaku 13949
       *   < settings 13956 < zoom 13967 < episode 13977）。
       * ⇒ 修法：不再按字符数截断，改为取**整个 `_onKey` 方法体**（结构边界提取），
       *   相对次序断言一条不少地保留。调大窗口或改绝对行号都是治标，会再次漂移。
       */
      final body = _escBranchBody(_page, i);
      final escWindow = body; // 兼容下方既有断言的命名
      expect(escWindow.indexOf('else if (_episodeSheetOpen)'), greaterThan(0),
          reason: '★★ Esc 分支里必须有选集分支（结构提取后不再受字符窗口限制）');
      final iBili = body.indexOf('else if (_biliSheetOpen)');
      final iSub = body.indexOf('else if (_subtitlePanelOpen)');
      final iDanmakuSearch = body.indexOf('else if (_danmakuSearchOpen)');
      final iDanmaku = body.indexOf('else if (_danmakuSheetOpen)');
      final iSettings = body.indexOf('else if (_settingsOpen)');
      final iZoom = body.indexOf('else if (_zoomOpen)');
      final iEpisode = body.indexOf('else if (_episodeSheetOpen)');
      expect(iBili, greaterThan(0), reason: '★ Esc 必须能关 B 站面板');
      expect(iSub, greaterThan(iBili), reason: '★ 字幕面板排在 B 站面板之后');
      expect(iDanmakuSearch, greaterThan(iSub),
          reason: '★ 第 12 项新增的搜索页必须排在字幕面板之后');
      expect(iDanmaku, greaterThan(iDanmakuSearch),
          reason: '★ 弹幕设置面板排在搜索页之后（Esc 先关搜索页再关设置面板）');
      expect(iSettings, greaterThan(iDanmaku), reason: '★ 设置面板排在弹幕面板之后');
      expect(iZoom, greaterThan(iSettings), reason: '★ 缩放滑条排在设置面板之后');
      expect(iEpisode, greaterThan(iZoom), reason: '★ 缩放滑条排在选集之前');
    });

    test('④ 挂载顺序：B 站面板画在弹幕面板之后（层序与 Esc 一致）', () {
      /*
       * ★★★ task-104：判据的 needle 跟着**挂载形态**走（铁律⑥）
       *
       * ```text
       * 改前：if (_danmakuSheetOpen) DanmakuSettingsDialog(...)
       *       ⇒ 判据找 'if (_danmakuSheetOpen)'
       * 改后：Positioned.fill(child: SheetExitMotion(visible: _danmakuSheetOpen, …))
       *       ⇒ 挂载点里已经没有 'if (_xOpen)' 这个字面量了
       *         （这正是「退出动画」的前提：常挂 + 只翻 visible ——
       *           写成 if (_xOpen) 时那个 Element 会被整个移除、
       *           didUpdateWidget 根本不跑，见 SheetExitMotion 的类文档）
       * ```
       * ⚠️ **语义一条都没放松**：仍然是「弹幕面板 → B 站面板 → 字幕面板」
       *    这个**层序**，只是从「找 if 分支」改成「找各自挂载块里的 visible:」。
       *    ★ 而 Esc 链的 `else if (_xSheetOpen)` 仍由上面 ③ 单独钉着
       *      （两处顺序必须一致，那条断言一字未动）。
       */
      final iDanmaku = _page.indexOf('visible: _danmakuSheetOpen,');
      final iBili = _page.indexOf('visible: _biliSheetOpen,');
      final iSub = _page.indexOf('visible: _subtitlePanelOpen,');
      expect(iDanmaku, greaterThan(0),
          reason: '★ 找不到弹幕面板的挂载点（SheetExitMotion 的 visible:）');
      expect(iBili, greaterThan(iDanmaku),
          reason: '★ 后画的在上层 ⇒ 新面板必须挂在弹幕面板之后');
      expect(iSub, greaterThan(iBili), reason: '★ 字幕面板排在 B 站面板之后');
    });
  });
  // ═══════════════════════════════════════════════════════════════════
  //  2. 起播取弹幕的优先级
  // ═══════════════════════════════════════════════════════════════════

  group('2. B 站弹幕：起播按 manual 分流（R2-#5：手绑的自动更新、非手绑的不套用）', () {
    test('① 起播只套用手动绑定（R2-#5），dandanplay 主路原样', () {
      final i0 = _page.indexOf('Future<void> _loadDanmakuNamed(');
      expect(i0, greaterThan(0));
      final iToken = _page.indexOf('final token = ++_danmakuFetchToken;', i0);
      final iClient = _page.indexOf('final client = _ensureDanmakuClient(', i0);
      expect(iToken, greaterThan(i0), reason: '★ 令牌仍在');
      // T27-13：这根针只锚前缀 `final client = _ensureDanmakuClient(`，
      // 不写死参数表 —— T27-05 给它加了 `unsignedLocal` 命名参数后调用点
      // 变成 `_ensureDanmakuClient(unsignedLocal: usingLocal);`，写死 `()`
      // 会让 indexOf 找不到返回 -1 ⇒ 假红（与被钉的顺序语义无关）。
      final iClientAll = iClient;
      expect(iClientAll, greaterThan(iToken),
          reason: '★ dandanplay 客户端的懒建必须在令牌之后（原有顺序不能动）');
      /*
       * ★★★ R2-#5 **最终语义**（2026-10-27 第二次裁定，逐字：
       *   > 我的意思是bilibi不要再自动绑定,手动绑定的以后就自动更新）
       *
       * # 2026-10-28 改（独立复核指出"只有源码级判据"之后）
       * ```text
       * 判据从"两条件拼在一行"抽成了**纯函数** `biliCidForAutoApply(...)`
       * （`lib/core/bili/bili_bind.dart`）⇒ 行为现在由
       * `test/zz_r2_5_bili_auto_apply_test.dart` 直接钉住（三态 + 边界），
       * 本条退回它该干的事：**守调用点没被绕过**。
       * ```
       * # 本条守什么
       * ```text
       * 起播路径必须**通过那个纯函数**决定要不要套用，且把 manual 当入参传进去：
       *   · 改成不看 manual（或直接把 binding 拿来用）⇒ 早期自动残留会被套用
       *     （就是 Owner 撞到的"又自动绑了"）；
       *   · 整段没有 ⇒ "手动绑定的以后就自动更新"失效。
       * 注入记录：`.probe/r2-5-manual-gate-inject.log`（旧形态）、
       *           `.probe/r2-5-purefn-inject.log`（抽成纯函数后）。
       * ```
       */
      final body = _page.substring(i0, iClientAll);
      final iPure = body.indexOf('biliCidForAutoApply(');
      expect(iPure, greaterThan(-1),
          reason: '★ 起播必须走三态判据的**唯一实现**（`biliCidForAutoApply`），'
              '不许在这里另写一份条件（两份判据迟早漂移）');
      final iManual = body.indexOf('manual: isManualBinding(', iPure);
      expect(iManual, greaterThan(iPure),
          reason: '★★ 必须把「这一部是不是手绑的」当入参传进去 —— '
              '不传就等于「自动绑定」复活（manual=false 的残留也会生效）');
      final iUse = body.indexOf('if (biliAutoCid > 0)', iManual);
      expect(iUse, greaterThan(iManual),
          reason: '★ 返回值必须真的被用来决定"要不要取这一集"（否则算出 0 也没用）');
    });

    test('② _loadBiliDanmaku 用的是同一套令牌/loading 骨架', () {
      final i0 = _page.indexOf('Future<void> _loadBiliDanmaku(');
      expect(i0, greaterThan(0));
      /*
       * ★★★ 2026-10-18（task-66 轨道 I）：窗口从「2600 个字符」改成
       *     「这个函数开头 → 下一个同级成员开头」。
       *
       * # 为什么必须改（这次真的被咬到了）
       * ```text
       * 2600 是个**字符数**魔数。task-66 在 `_loadBiliDanmaku` 里加了
       * 一段说明"手动绑定后也要聚合"的注释（约 900 字）⇒ 后面的断言
       * 全被推出窗口 ⇒ 本条**假红**（代码完全正确，只是注释变长了）。
       *
       * 实测：
       *   HEAD    stripComments 后 panelPinHead 在窗口内 offset 1520
       *   改后                  offset 1907，第二条针被推到 2600 之外
       * ⇒ 只要有人往这个函数加注释，本条就随机红。这不是判据，是定时炸弹。
       * ```
       * # 新窗口为什么更严而不是更松
       * ```text
       * 旧窗口：i0 .. i0+2600（可能**跨进下一个函数**，钉到不属于它的代码）
       * 新窗口：i0 .. 下一个同级成员开头（边界精确，不漏也不多）
       * ```
       * ⚠️ 判据语义**一条都没放宽** —— 下面每条 expect 原样保留。
       */
      final body = _memberSlice(_page, i0);
      expect(body.contains('final token = ++_danmakuFetchToken;'), isTrue,
          reason: '★ 换集时旧响应必须被丢掉（与 dandanplay 同一条规矩）');
      // Both async boundaries must reject stale tokens and adopted sessions.
      final compactBody = body.replaceAll(RegExp(r'\s+'), ' ');
      final iGeneration = compactBody.indexOf('final generation = _playSessionGen;');
      final iUpdate = compactBody.indexOf('final r = await updateDanmaku(');
      final iFailure = compactBody.indexOf('if (!r.ok)', iUpdate);
      final iAggregate = compactBody.indexOf('final agg = await _aggregateDanmaku(');
      final iPublish = compactBody.indexOf('_danmakuComments = agg.comments;', iAggregate);
      expect(iGeneration, greaterThan(-1), reason: '★ 必须捕获当前播放会话');
      expect(iUpdate, greaterThan(iGeneration));
      expect(iFailure, greaterThan(iUpdate));
      expect(iAggregate, greaterThan(iFailure));
      expect(iPublish, greaterThan(iAggregate));
      const staleGuard = 'if (!mounted || token != _danmakuFetchToken || '
          'generation != _playSessionGen) { return; }';
      expect(compactBody.substring(iUpdate, iFailure).contains(staleGuard), isTrue,
          reason: '★★ 令牌判据不能省 —— 外部请求返回后先拒绝旧令牌和旧会话');
      expect(compactBody.substring(iAggregate, iPublish).contains(staleGuard), isTrue,
          reason: '★★ 聚合返回后仍须拒绝旧令牌和旧会话，才能发布弹幕');
      expect(body.contains('_danmakuLoading = true;'), isTrue);
      expect(body.contains('_danmakuLoading = false;'), isTrue);
      /*
       * ⚠️ 2026-10-18：`= r.comments;` 在这条路上**已按 task-66 改掉**
       *    （改成聚合后的 `= agg.comments;`，否则手动绑定后插件那份弹幕消失）。
       *    ⇒ 针跟着改成新形态，判据强度不变（仍钉"成功支必须把结果灌进渲染层"）。
       */
      expect(body.contains('_danmakuComments = agg.comments;'), isTrue,
          reason: '★ task-66：成功支必须灌**聚合后**的结果（两条来源合并）');
      /*
       * ★★★ OPS-10 B（业主 1009 B②「还是显示 没收到凭证」）的刻意修复：
       *   三处状态文案都加了**来源前缀**（player_page.dart:4733 dandanplay 前缀 /
       *   :5468 与 :5510 B 站前缀）—— 用户要能分清这批弹幕是哪个源给的
       *   （B 站不要凭证、dandanplay 要，这正是他排错时要分清的那件事）。
       *   ⇒ 旧针 `_danmakuStatus = r.summary;` 在 lib 里已**不存在**。
       *
       * ⚠️ 这一针钉的是**两条**语义，比旧针更严：
       *   ① 赋值右边必须仍是 `r.summary`（不能换字段、不能写死字符串）；
       *   ② 左边必须带「外部视频站 · 」前缀（不能退回无前缀形态）。
       *   用 r"..." 原串是为了让 `${r.summary}` 里的 `$` 保持字面量。
       */
      expect(body.contains(r"_danmakuStatus = '外部视频站 · ${r.summary}';"), isTrue,
          reason: '★★ OPS-10 B：B 站这一支的状态文案必须带来源前缀 —— '
              '业主 1009 B② 要求能分清弹幕来自哪个源');

      /*
       * ★★★ OPS-10 B 补钉：5489 与 5543 这两条**面板读数**此前没人钉 ——
       *   同一个 2600 窗口里有**两条**同形串（5489 属 _loadBiliDanmaku，
       *   5543 属 _biliApplyComments），所以「窗口里 contains 一次」是弱钉法：
       *   命中一条就绿，退回另一条照样绿 ⇒ 等于只钉住一半。
       *   这里改成：先用带**后文上下文**的唯一串各钉一条，再断言窗口内该形态
       *   恰好 2 次（两条都在）。
       *   ⚠️ 两处的**上文完全相同**（都是 _danmakuSettings.copyWith(... clearError: true,），
       *      能分开它们的只有后文：5489 之后是 _biliCid = cid;，
       *      5543 之后是 _biliCid = r.cid;（各自全文件唯一，实测见
       *      .probe/ops/BSTATUS-report.md §2）。
       *   ⚠️ 针头必须写成 r"..." 原串：针里的 ${r.summary} 是**源码字面量**，
       *      普通字面量会被 Dart 当插值 ⇒ 针永远找不到（假红）。
       *      换行只能用 '...\n...' 拼（raw string 里的 \n 是两个字符）。
       *   ⚠️ 两条独立针写在**计数断言之前**：退回某一条时失败信息才能点名是
       *      5489 还是 5543（计数断言先跑的话只会说「实测 1 次」）。
       */
      const panelPinHead = r"status: '外部视频站 · ${r.summary}',";
      // 针身用**插值**拼接：相邻字面量接不了标识符，而 '+' 拼串会被
      // prefer_interpolation_to_compose_strings 报 lint（const 也不允许 '+'）。
      const pin5489 = '$panelPinHead\n      );\n    });\n    _biliCid = cid;';
      const pin5543 = '$panelPinHead\n      );\n    });\n    _biliCid = r.cid;';
      /*
       * ★★★ 2026-10-18（task-66 轨道 I）：两条针**各自定位于它所属的函数**。
       *
       * # 改前为什么把两条都放在 `_loadBiliDanmaku` 的窗口里
       * ```text
       * 旧窗口是 `i0 .. i0+2600`（字符数魔数）。当时这个长度**恰好**
       * 跨进了下一个函数 `_biliApplyComments`，所以两条针能在同一个
       * `body` 里各找到一次 —— 那是**巧合**，不是设计。
       * ```
       * # 现在为什么必须分开
       * ```text
       * 窗口改成按函数边界切（见上方 _memberSlice 的说明）⇒
       * `_loadBiliDanmaku` 的切片**不再**包含 `_biliApplyComments`
       * ⇒ pin5543 在那个 body 里必然找不到。
       * ```
       * ⚠️ 判据强度**不变**：仍然是"两条都要在、各钉一次、退回无前缀形态当场红"，
       *    只是各自在**正确的函数体**里查 —— 这比原来更严（原来靠窗口跨函数
       *    才能同时看到两条，窗口一缩就假红）。
       */
      final applyBody = _memberSlice(
        _page,
        _page.indexOf('Future<void> _biliApplyComments('),
      );
      expect(body.contains(pin5489), isTrue,
          reason: '★★ 5489（_loadBiliDanmaku 收尾）的面板读数必须带「外部视频站 · 」前缀，'
              '且后面紧跟 _biliCid = cid; —— 退回 status: r.summary, 当场红');
      expect(applyBody.contains(pin5543), isTrue,
          reason: '★★ 5543（_biliApplyComments 收尾）的面板读数必须带「外部视频站 · 」前缀，'
              '且后面紧跟 _biliCid = r.cid; —— 退回 status: r.summary, 当场红');
      // 两条都在各自函数体里恰好一次（防止"写两遍蒙对一边"）
      indexOfExactly(body, panelPinHead, want: 1,
          why: '★★ 5489 在 _loadBiliDanmaku 里必须**恰好一次**');
      indexOfExactly(applyBody, panelPinHead, want: 1,
          why: '★★ 5543 在 _biliApplyComments 里必须**恰好一次**；'
              '只写一次 contains 的话退回其中一条照样绿（= 只钉住一半）');
      // ignore: avoid_print
      print('[BSTATUS] i0=$i0 len=${body.length} / 5489=${body.indexOf(pin5489)}'
          ' / applyLen=${applyBody.length} 5543=${applyBody.indexOf(pin5543)}');
      expect(body.contains('markBiliSynced();'), isTrue,
          reason: '★ 同步时间要记，否则自动更新永远认为缓存还新鲜');
    });

    test('③ 用的是 B 站自己的解析器（9 段），不是 DanmakuComment.parse（4 段）', () {
      /*
       * ★ 施工单 §6 记的坑：B 站 p 是 9 段（颜色在下标 3），
       *   dandanplay 是 4 段（颜色在下标 2）。复用后者 = 所有弹幕颜色错位。
       *   宿主这一层**不该出现任何 p 的解析** —— 解析全在 core 里。
       */
      expect(_page.contains('parseBiliDanmakuEntry'), isFalse,
          reason: '★ 解析是 core 的事，宿主不该碰');
      expect(_page.contains('DanmakuComment.parse'), isFalse,
          reason: '★★ 绝不能复用 4 段解析器（B 站是 9 段，颜色会错位）');
      expect(_page.contains('updateDanmaku('), isTrue);
      expect(_page.contains('bindFromInput('), isTrue);
    });

    test('④ 切集与集列表变化都会触发自动刷新', () {
      final iGoto = _page.indexOf('Future<void> _gotoEpisode(');
      expect(iGoto, greaterThan(0));
      final gotoBody = _memberSlice(_page, iGoto);
      expect(
        gotoBody.contains('if (biliAutoUpdateEnabled()) unawaited(_biliAutoRefresh());'),
        isTrue,
        reason: '★ 切集后不刷 ⇒ 新一集放着上一集的弹幕',
      );
      expect(
        gotoBody.indexOf('unawaited(_biliAutoRefresh());'),
        lessThan(gotoBody.indexOf('await _reload();')),
        reason: '★ 先刷弹幕再重启流：用户切过去时弹幕已经是新一集的',
      );

      final iUpd = _page.indexOf('void updateEpisodes(');
      // ignore: unnecessary_statements
      expect(iUpd, greaterThan(0));
      final updBody = _memberSlice(_page, iUpd);
      expect(
        updBody.contains('if (biliAutoUpdateEnabled()) unawaited(_biliAutoRefresh());'),
        isTrue,
        reason: '★ 集列表被换掉 ⇒ 本地集序到 cid 的映射可能变了，要重刷',
      );
    });

    test('⑤ 解绑真的清记录；不带 manual 的裸套用形态不许回来（R2-#5）', () {
      final i0 = _page.indexOf('void _biliUnbind()');
      expect(i0, greaterThan(0));
      final body = _memberSlice(_page, i0);
      expect(body.contains('_unbindDanmakuRoute(DanmakuBindRoute.bili);'), isTrue,
          reason: 'Panel removal shares the current-session unbind path');
      // Actual removal, other-feed retention and late replies are checked by
      // the mounted PlayerPage cases in the binding-session suite.
      expect(_page.contains('if (biliBind != null && !biliBind.isEmpty) {'), isFalse,
          reason: '★★ R2-#5（2026-10-27）：**不带 manual 判据**的套用形态不许回来 —— '
              '它会让 manual=false 的历史残留也被自动套用（Owner 眼中的「自动绑定」）');
    });

    /*
     * ★★ 覆盖缺口**已闭合**（2026-10-28，独立复核指出后当天解决）：
     * ```text
     * 缺口：本组 ①⑤⑦ 都是源码级判据，证明不了"运行时 manual=false 真的不套用"。
     * 三次夹具尝试全部失败（都记在下方，别再重踩），最后换的思路是**在生产侧开缝**：
     *   把三态判据抽成纯函数 `biliCidForAutoApply(binding:, manual:, episodeIndex:)`
     *   （`lib/core/bili/bili_bind.dart:295`）⇒ 行为立刻变成可单测的。
     *   ⇒ 行为级判据：`test/zz_r2_5_bili_auto_apply_test.dart`（4 条：三态 + 越界/无 cid）
     *     注入（把 `if (!manual) return 0;` 改成 `if (false)`）⇒ ② 真红
     *     （`Expected <0> / Actual <4242>`，日志 `.probe/r2-5-purefn-inject.log`）
     *   ⇒ 本条（源码级）退回它该干的：**守调用点没被绕过**（必须走那个纯函数、必须把
     *     manual 当入参传进去）。注入（把 `manual: isManualBinding(...)` 改成 `manual: true`）
     *     ⇒ 本条红。
     * ```
     * # 三次失败尝试的结论（留档，避免重复投入）
     * ```text
     * v1 假 HttpClient —— 只换传输层，`updateDanmaku` 的分页/鉴权/重试仍在跑 ⇒ 挂死。
     * v2 假 BiliApi  + await 探针 —— 挂死（3:15 did not complete）。
     * v3 假 BiliApi  + unawaited+pump —— 两条都在 0 秒 did not complete。
     * 已核：`updateDanmaku` 在 `danmaku()` 之前没有 await 其它 I/O；`markBiliSynced()` 是 void。
     * ⇒ 卡点是这条链"等帧/等定时器"的语义与 flutter_test 的假时钟互锁，
     *   不是夹具写错 ⇒ **不要再用测试技巧去绕，直接在生产侧开缝**。
     * ```
     */
    test('⑦ 切集自动刷新也先问 manual（R2-#5 的第二条消费路径）', () {
      /*
       * ★ 为什么单独一条：起播那条改对了**不代表**这条对。
       * `_biliAutoRefresh` 被 `updateEpisodes` / `_gotoEpisode` 调用，前置只有
       * `biliAutoUpdateEnabled()`（全局开关）⇒ 若它不看 manual，
       * manual=false 的残留照样会在"切一集"时自动套用 ⇒ Owner 的现象原样复现。
       * 注入：删掉这行门控 ⇒ 本条红（`.probe/r2-5-manual-gate-inject.log`）。
       */
      final i0 = _page.indexOf('Future<void> _biliAutoRefresh() async {');
      expect(i0, greaterThan(0), reason: '★ 方法还在');
      final body = _memberSlice(_page, i0);
      final iProvider = indexOfExactly(body, 'final provider = _provider;');
      final iId = indexOfExactly(body, 'final id = _contentId;');
      final iGate = indexOfExactly(
          body, 'if (!isManualBinding(provider, id)) return;',
          why: '★★ 自动刷新必须先问当前作品的 manual，不能套用残留绑定');
      final iBind = indexOfExactly(body, 'final b = loadBinding(provider, id);',
          why: '★ 用同一组捕获的当前作品身份读绑定');
      expect(iProvider, lessThan(iGate), reason: '★ 先捕获当前 provider');
      expect(iId, lessThan(iGate), reason: '★ 先捕获当前作品 id');
      expect(iGate, lessThan(iBind),
          reason: '★ 门控在读绑定**之前**（先判够不够格，再去取数据）');
    });

    test('⑥ 客户端在 dispose 里被 close（与 dandanplay 同段收尾）', () {
      final iClose = indexOfExactly(_page, '_biliApi?.close();');
      final iPlayer = _page.indexOf('_player.dispose();');
      expect(iClose, lessThan(iPlayer),
          reason: '★ 与 _danmakuClient?.close() 同一段收尾（其它资源之前）');
    });
  });
  // ═══════════════════════════════════════════════════════════════════
  //  3. 入口（弹幕面板 → B 站面板）
  // ═══════════════════════════════════════════════════════════════════

  group('3. 入口：弹幕面板里的「外部弹幕…」', () {
    test('① 宿主把 onOpenBili 接上了', () {
      expect(_page.contains('onOpenBili: _openBiliSheet,'), isTrue,
          reason: '★ 不接 ⇒ 面板里那枚按钮永远是 null ⇒ 不画（用户找不到入口）');
      final i0 = _page.indexOf('void _openBiliSheet()');
      expect(i0, greaterThan(0));
      final body = _page.substring(i0, i0 + 1800);
      expect(body.contains('_biliSheetOpen = true;'), isTrue);
      expect(body.contains('_danmakuSheetOpen = false;'), isTrue,
          reason: '★ 两个都是全屏 scrim ⇒ 同时开着时 Esc 关的层会与用户看见的不一致');
      expect(body.contains('_biliPanelToken = _danmakuFetchToken;'), isTrue,
          reason: '★ 必须记下「打开面板时是哪一集」');
    });

    testWidgets('② 面板真渲染：传了 onOpenBili 就有按钮，点了会回调', (t) async {
      var opened = 0;
      await t.pumpWidget(_host(_danmakuDialog(onOpenBili: () => opened++)));
      await t.pumpAndSettle();
      /*
       * 2026-10-15: the panel now has tabs, and the bili entry lives under the
       * "来源" (source) tab -- the "显示" (display) tab is what opens first.
       *
       * So the real user flow is: open panel -> tap "bilibili" -> tap the button.
       * The test has to do the same; asserting the button is on screen without
       * switching tabs would be asserting a layout we deliberately moved away
       * from. The contract being guarded (a passed onOpenBili really renders and
       * really fires) is unchanged.
       *
       * 2026-10-15 (second revision): the panel now has three tabs
       * (配置 / bilibili / 弹弹play), so the tab is named after the source itself
       * instead of the generic "来源".
       *
       * ★ 2026-10-18 第四版（Owner 亲自截图第 ① 条）：
       *   「bilibili的弹幕设置怎么没了」
       *   ⇒ 第三版把它藏成「插件提供」里一枚叫「外部弹幕…」的按钮 ——
       *      **减少点击层数 ≠ 提高可发现性**，藏在别的名字下等于没有。
       *   ⇒ 现在它在「弹幕来源」页签里是**平级的一行**，名字就叫出来，
       *      右侧动作按钮从「外部弹幕…」改成「打开…」。
       */
      await t.tap(find.text('弹幕来源'));
      await t.pumpAndSettle();
      final btn = find.widgetWithText(ui.TextButton, '打开…');
      expect(btn, findsOneWidget);
      /*
       * ⚠️ 按钮在面板末尾 —— 800×600 的测试面里它在屏幕外，
       *    `t.tap` 会打印 "would not hit test on the specified widget" 然后
       *    静默不触发。必须先滚进视口（`player_capability_test.dart:1114`
       *    就是这么滚 chip 的）。
       */
      await t.scrollUntilVisible(
        btn,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await t.pumpAndSettle();
      expect(btn.hitTestable(), findsOneWidget,
          reason: '★ 滚到底都点不到 ⇒ 按钮被裁在面板可视区之外');
      await t.tap(btn);
      await t.pumpAndSettle();
      expect(opened, 1);
    });

    testWidgets('③ 没传 onOpenBili ⇒ 那一行的动作按钮不画（旧宿主零破坏）', (t) async {
      await t.pumpWidget(_host(_danmakuDialog()));
      await t.pumpAndSettle();
      // 同上：来源行现在在「弹幕来源」页签下。
      await t.tap(find.text('弹幕来源'));
      await t.pumpAndSettle();
      expect(find.text('打开…'), findsNothing,
          reason: '★ 面板可以被别的宿主复用而不带上那个源 —— 那时不该有这枚按钮');
      /*
       * ★ 但那一行**仍然在**（只是没有动作按钮）——
       *   它如实说"未绑定"，用户才知道这条路存在、需要宿主支持。
       *   这与改前"整枚按钮不画"不同：现在**可见性**与**可操作性**分开了。
       */
      expect(find.text('本片源自带'), findsOneWidget,
          reason: '阳性对照：来源行本身仍在');
    });

    test('④ 面板里那个入口是可选的（onOpenBili 声明为可空）', () {
      expect(_dialog.contains('this.onOpenBili,'), isTrue,
          reason: '★ 不能设成 required —— 那会让既有的两处调用点编译不过');
      expect(_dialog.contains('final VoidCallback? onOpenBili;'), isTrue);
      /*
       * ★ 2026-10-18 第四版（Owner 第 1 条）：
       *   入口从「请求」节里那枚 `TextButton.icon('外部弹幕…')`
       *   搬到了「弹幕来源」页签的**平级一行**（`_sourceRow` 的 trailing）。
       *   ⇒ 判据跟着换形态，但语义不变：**为 null 时那个动作不画**。
       */
      expect(
        _dialog.contains(
          'trailing: widget.onOpenBili == null\n              ? null\n              : _rowAction(\'打开…\', widget.onOpenBili!),',
        ),
        isTrue,
        reason: '★ 为 null 时那一行的动作按钮不画（旧宿主零破坏）',
      );
      /*
       * 反向：上一版那枚重复的按钮**必须已经删掉** ——
       * 两个入口指向同一个回调会让用户问"有什么区别"（看图台抓到的）。
       */
      expect(_dialog.contains("'外部弹幕…'"), isFalse,
          reason: '★★ 重复入口已删（来源行里的「打开…」是唯一入口）');
    });
  });

  // ═══════════════════════════════════════════════════════════════════
  //  4. 导入的失败路径（垃圾输入 ⇒ 一个请求都不发）
  // ═══════════════════════════════════════════════════════════════════

  group('4. 导入的失败路径', () {
    setUp(UiPrefs.debugResetForTest);

    test('① 垃圾输入 ⇒ ArgumentError，且一个请求都不发', () async {
      final api = _NoNetApi();
      await expectLater(
        bindFromInput(
          api: api,
          input: '这不是 BV 号',
          provider: 'demo',
          id: 'id1',
          localTitle: '某番',
          episodeTitles: const <String>['第1集'],
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(api.calls, 0,
          reason: '★★ 解析失败必须在发请求之前抛 —— 用户粘错一段文本不该打三个 API');
    });

    test('② 宿主把 ArgumentError 翻译成用户看得懂的那句话', () {
      final i0 = _page.indexOf('Future<void> _biliImport(');
      expect(i0, greaterThan(0));
      final body = _page.substring(i0, i0 + 2600);
      expect(body.contains('on ArgumentError catch (e)'), isTrue,
          reason: '★ 必须单独接住 ArgumentError（它跟网络错误不是一回事）');
      expect(body.contains('没认出 BV 号 / av 号 / 链接：'), isTrue,
          reason: '★ 这句话要与 core 里的原话对得上（施工单 §9 第④条）');
      expect(body.contains('_biliFail('), isTrue);
    });

    test('③ 自动更新的闸门语义：开关默认开、间隔默认 30 且被夹到 5~1440', () {
      /*
       * ★ 这条守的是 `_biliAutoRefresh` 的**前置条件**：
       *   它第一行 `if (!shouldAutoUpdate(cid: cid)) return;` —— 如果
       *   闸门语义写反了（比如默认关），用户会觉得「自动更新没生效」。
       *   宿主侧那两处调用点（切集 / 集列表）在 ④ 里已经断言过。
       */
      expect(biliAutoUpdateEnabled(), isTrue, reason: '★ 默认必须是**开**');
      expect(biliAutoUpdateInterval(), defaultIntervalMinutes);
      expect(defaultIntervalMinutes, 30);
      setBiliAutoUpdateEnabled(false);
      expect(shouldAutoUpdate(cid: 12345), isFalse,
          reason: '★ 开关关了 ⇒ 一次都不该刷');
      setBiliAutoUpdateEnabled(true);
      setBiliAutoUpdateInterval(1);
      expect(biliAutoUpdateInterval(), 5, reason: '★ 下限 5 分钟');
      setBiliAutoUpdateInterval(99999);
      expect(biliAutoUpdateInterval(), 1440, reason: '★ 上限 24 小时');
      UiPrefs.set(BiliPrefs.intervalKey, '不是数字');
      expect(biliAutoUpdateInterval(), defaultIntervalMinutes,
          reason: '★ 坏偏好不该让自动更新停摆');
    });

    test('④ 失败后 loading 归位（否则按钮永远转圈）', () {
      final i0 = _page.indexOf('void _biliFail(String msg)');
      expect(i0, greaterThan(0));
      final body = _page.substring(i0, i0 + 600);
      expect(body.contains('loading: false,'), isTrue);
      expect(body.contains('error: DanmakuException(msg),'), isTrue,
          reason: '★ 面板的 _errorSection 读的就是 DanmakuException.message');
    });
  });
}

/// 从 `if (k == LogicalKeyboardKey.escape ||` 起，按**花括号配对**取出整段
/// Esc 分派分支体。
///
/// # 为什么不再用固定字符窗口
/// ```text
/// 旧写法：`_page.substring(i, i + 700)`。
/// 第 12 项新增 `else if (_danmakuSearchOpen)` 后，`_episodeSheetOpen`
/// 被挤出 700 窗口 ⇒ indexOf 返回 -1 ⇒ 误报"生产次序错了"。
/// 生产次序其实一直是对的（search < danmaku < settings < zoom < episode）。
/// ⇒ 按结构边界提取：只要分支还在，无论前面加多少分支都能取到；
///   而"相对次序"这个真正的不变量一条不少地保留。
/// ```
String _escBranchBody(String page, int start) {
  // 从 start 往后找到第一个 '{'，再配对到对应的 '}'
  final open = page.indexOf('{', start);
  if (open < 0) return page.substring(start);
  var depth = 0;
  for (var k = open; k < page.length; k++) {
    final c = page.codeUnitAt(k);
    if (c == 0x7B) {
      depth++;
    } else if (c == 0x7D) {
      depth--;
      if (depth == 0) return page.substring(start, k + 1);
    }
  }
  return page.substring(start);
}

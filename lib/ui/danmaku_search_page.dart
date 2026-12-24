import 'package:material_ui/material_ui.dart';

import 'widgets/miuix_controls.dart' as ui;
import 'widgets/app_menu.dart';
import 'widgets/settings_dropdown.dart';
import 'widgets/settings_tabs.dart';

import 'package:flutter/foundation.dart' show listEquals;

import '../core/danmaku.dart';
import '../core/batch_bind.dart';
import '../core/models.dart' show PluginDanmakuCandidate;
import '../core/sourin_api.dart' show PlaybackErrorText;
import 'widgets/danmaku_settings_dialog.dart';
import 'widgets/app_dialog_shell.dart';
import 'widgets/cover_image.dart';
import 'tokens.dart';

/// 单个独立弹幕插件在搜索页中的状态快照（宿主持有，页面只读展示）。
@immutable
class DanmakuPluginSearchChannel {
  const DanmakuPluginSearchChannel({
    required this.pluginId,
    required this.name,
    this.loading = false,
    this.searched = false,
    this.results = const <PluginDanmakuCandidate>[],
    this.error,
  });

  final String pluginId;
  final String name;
  final bool loading;
  final bool searched;
  final List<PluginDanmakuCandidate> results;
  final String? error;
}

/// Session-owned, in-memory search draft. The host controls its lifetime.
class DanmakuSearchDraft {
  DanmakuSearchDraft({
    this.keyword = '',
    Set<int>? selectedEpisodeIds,
    this.previewing = false,
  }) : selectedEpisodeIds = {...?selectedEpisodeIds};
  String keyword;
  final Set<int> selectedEpisodeIds;
  bool previewing;

  // Transient editor state stays with the playback session, never UiPrefs.
  bool keywordEdited = false;
  double scrollOffset = 0;
  int channelIndex = 0;
  final Map<int, int> assignments = {};
  final List<int> episodeOrder = [];
}

/// Host-owned search and binding state with an optional session draft.
class DanmakuSearchPage extends StatefulWidget {
  const DanmakuSearchPage({
    super.key,
    required this.state,
    required this.localTitles,
    required this.onSearch,
    required this.onPickMatch,
    required this.onBatchBind,
    this.onBatchBindPlan,
    this.pluginChannels = const <DanmakuPluginSearchChannel>[],
    this.onPluginSearch,
    this.onPluginPickCandidate,
    this.onPluginBatchBind,
    this.initialPluginId,
    required this.onClose,
    this.draft,
    this.bindingEditor,
    this.onReload,
    this.onOpenLocal,
    this.workTitle,
    this.onBack,
  });
  final DanmakuSettingsState state;
  final List<String> localTitles;
  final ValueChanged<String> onSearch;
  final ValueChanged<DanmakuMatch> onPickMatch;
  final ValueChanged<List<DanmakuMatch>> onBatchBind;

  /// 把用户确认过的映射交给宿主（含改号与拖动后的顺序）。
  final void Function(List<BatchBindPlanItem> items, String workTitle)?
  onBatchBindPlan;

  /// 已启用的独立弹幕插件搜索渠道（动态渲染）。
  final List<DanmakuPluginSearchChannel> pluginChannels;

  /// 触发指定独立弹幕插件搜索。
  final void Function(String pluginId, String keyword)? onPluginSearch;

  /// 单集绑定指定独立弹幕插件的候选。
  final void Function(String pluginId, PluginDanmakuCandidate candidate)?
  onPluginPickCandidate;

  /// 批量绑定指定独立弹幕插件的候选集合。
  final void Function(
    String pluginId,
    List<PluginDanmakuCandidate> items,
    String workTitle,
  )?
  onPluginBatchBind;

  /// 可选初始聚焦的独立弹幕插件 ID。
  final String? initialPluginId;

  final VoidCallback onClose;
  final VoidCallback? onBack;
  final VoidCallback? onReload;
  final VoidCallback? onOpenLocal;
  final DanmakuSearchDraft? draft;

  /// Live bindings/callbacks remain owned by the existing player controller.
  final Widget? bindingEditor;

  /// 当前在给哪一部作品搜弹幕（宿主传进来；空 = 未知）。
  final String? workTitle;

  @override
  State<DanmakuSearchPage> createState() => _DanmakuSearchPageState();
}

class _DanmakuSearchPageState extends State<DanmakuSearchPage> {
  final _keyword = TextEditingController();
  late final ScrollController _resultsScroll;
  final _previewAnchor = GlobalKey();
  final _selected = <int>{};
  final Map<String, Set<String>> _pluginSelected = <String, Set<String>>{};
  bool _preview = false;
  bool _dispatching = false;

  /// 0 = 全部，1 = dan-api，2 + i = widget.pluginChannels[i]
  int _channelIndex = 0;

  /// 候选 episodeId → 本地集下标（-1 = 明确不绑定）；缺省由计划决定
  final Map<int, int> _assign = <int, int>{};

  /// 预览行的**用户顺序**（本地集下标）；拖动改它
  List<int> _order = <int>[];
  @override
  void initState() {
    super.initState();
    /*
     * ══════════════════════════════════════════════════════════════════
     * ★★★ N4-2（2026-10-27）：**默认必须填剧名**（Owner 原话："默认没有
     *      填充剧的名字"）
     * ══════════════════════════════════════════════════════════════════
     *
     * # 根因（读码即可证，不是猜）
     * ```text
     * 改前：_keyword.text = draft?.keyword ?? widget.state.searchKeyword;
     *
     * `??` 只在**左侧是 null** 时右转。而 `DanmakuSearchDraft()` 的
     * 默认 `keyword = ''`（**空串，不是 null**，见本文件 :10）⇒
     * 挂载点 `player_page.dart:2131` 造的正是一个默认 draft ⇒
     * 左侧 '' 赢，右侧 `state.searchKeyword`（宿主已经算好的剧名，
     * 见 `player_page.dart:7934` 那段长注释）**永远拿不到**。
     * ⇒ 页面打开是空的。这就是 Owner 看到的现象。
     * ```
     *
     * # 修法：把"空"和"有内容"分开判，而不是靠 `??`
     * ```text
     * draft.keyword 非空  ⇒ 用它的（跨卸载恢复用户自己打的词，旧11 语义）
     * draft.keyword 为空  ⇒ 回退宿主的 `state.searchKeyword`（剧名预填）
     * 两者都为空          ⇒ 保持空（阴性对照：没有剧名时不许报错、不许填占位串）
     * ```
     *
     * # 为什么改判据而不是改默认值
     * ```text
     * 把 `DanmakuSearchDraft.keyword` 默认改成 null 也能过，但那要动
     * 一个**被两处宿主共用的模型**，且会让"用户主动清空输入框"这一态
     * 与"从没输入过"混在一起（清空后 draft.keyword == '' 又会去回退
     * 宿主剧名 ⇒ 用户清不掉）。在**消费点**判空是范围最小、语义最准的。
     * ```
     */
    final draft = widget.draft;
    final restored = draft?.keyword ?? '';
    _keyword.text = restored.isNotEmpty || (draft?.keywordEdited ?? false)
        ? restored
        : widget.state.searchKeyword;
    _resultsScroll = ScrollController(
      initialScrollOffset: draft?.scrollOffset ?? 0,
    )..addListener(_saveDraft);
    final maxChannel = 1 + widget.pluginChannels.length;
    final initialPid = widget.initialPluginId?.trim() ?? '';
    if (initialPid.isNotEmpty) {
      final idx = widget.pluginChannels.indexWhere(
        (c) => c.pluginId == initialPid,
      );
      _channelIndex = idx >= 0 ? 2 + idx : 0;
    } else {
      _channelIndex = (draft?.channelIndex ?? 0).clamp(0, maxChannel);
    }
    _assign.addAll(draft?.assignments ?? const <int, int>{});
    _order.addAll(draft?.episodeOrder ?? const <int>[]);
    _selected.addAll(draft?.selectedEpisodeIds ?? <int>{});
    _preview = draft?.previewing ?? false;
    if (_preview) _seedAssign();
    _keyword.addListener(_saveDraft);
  }

  void _saveDraft() {
    final draft = widget.draft;
    if (draft == null) return;
    draft.keyword = _keyword.text;
    draft.keywordEdited = true;
    draft.channelIndex = _channelIndex;
    if (_resultsScroll.hasClients) draft.scrollOffset = _resultsScroll.offset;
    draft.assignments
      ..clear()
      ..addAll(_assign);
    draft.episodeOrder
      ..clear()
      ..addAll(_order);
    draft.selectedEpisodeIds
      ..clear()
      ..addAll(_selected);
    draft.previewing = _preview;
  }

  @override
  void dispose() {
    _saveDraft();
    _keyword.removeListener(_saveDraft);
    _keyword.dispose();
    _resultsScroll.removeListener(_saveDraft);
    _resultsScroll.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant DanmakuSearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final available = widget.state.searchResults
        .map((m) => m.episodeId)
        .toSet();
    _selected.removeWhere((id) => !available.contains(id));
    if (oldWidget.state.searchResults != widget.state.searchResults ||
        oldWidget.state.searchKeyword != widget.state.searchKeyword ||
        !listEquals(oldWidget.localTitles, widget.localTitles)) {
      _preview = false;
      _assign.clear();
      _order.clear();
    }
    final maxChannel = 1 + widget.pluginChannels.length;
    if (_channelIndex > maxChannel) {
      _channelIndex = 0;
    }
    final anyPluginLoading = widget.pluginChannels.any((c) => c.loading);
    final oldPluginLoading = oldWidget.pluginChannels.any((c) => c.loading);
    if (!widget.state.searchLoading &&
        !anyPluginLoading &&
        (oldWidget.state.searchLoading ||
            oldPluginLoading ||
            oldWidget.state.searchResults != widget.state.searchResults ||
            oldWidget.state.searchError != widget.state.searchError ||
            oldWidget.pluginChannels != widget.pluginChannels)) {
      _dispatching = false;
    }
    _saveDraft();
  }

  /// 候选行的标题：番剧名 · 第N集（解析不出集号就用原集名；都没有就说"无集名"）
  ///
  /// ⚠️ 集号**只能从 `episodeTitle` 解析** —— 这个结论来自
  /// `danmaku.dart` 的实测注释与真实响应夹具（`episodes[]` 只有
  /// `episodeId` / `episodeTitle` 两个键），**不是本次实网读数**
  /// （2026-10-26 两个公共实例都连不上，见 `.probe/item11-*.log`）。
  String _candidateTitle(DanmakuMatch m) {
    final no = episodeNumberFrom(m.episodeTitle);
    final work = m.animeTitle.trim();
    final epTitle = m.episodeTitle.trim();
    final ep = no != null ? '第$no集' : (epTitle.isNotEmpty ? epTitle : '无集名');
    return work.isEmpty ? ep : '$work · $ep';
  }

  /// 用计划给 `_assign` 播种（只在用户还没改过时；改过的不覆盖）
  void _seedAssign() {
    final plan = buildBatchBindPlan(
      localTitles: widget.localTitles,
      matches: _selected.isEmpty
          ? widget.state.searchResults
          : widget.state.searchResults
                .where((m) => _selected.contains(m.episodeId))
                .toList(),
    );
    for (final it in plan.items) {
      _assign.putIfAbsent(it.episodeId, () => it.episodeIndex);
    }
    if (_order.isEmpty) {
      _order = <int>[
        for (final it in plan.items)
          if (_assign[it.episodeId] == it.episodeIndex) it.episodeIndex,
      ];
    }
  }

  /// 用户确认后的映射（**顺序 = 拖动结果**）
  List<BatchBindPlanItem> _planItems() {
    final byLocal = <int, DanmakuMatch>{};
    for (final m in widget.state.searchResults) {
      final idx = _assign[m.episodeId];
      if (idx == null || idx < 0) continue;
      if (!_selected.contains(m.episodeId)) continue;
      byLocal[idx] = m;
    }
    final order = <int>[
      for (final i in _order)
        if (byLocal.containsKey(i)) i,
      for (final i in byLocal.keys)
        if (!_order.contains(i)) i,
    ];
    return <BatchBindPlanItem>[
      for (final i in order)
        BatchBindPlanItem(
          episodeIndex: i,
          episodeId: byLocal[i]!.episodeId,
          episodeTitle: byLocal[i]!.episodeTitle,
          shift: byLocal[i]!.shift,
          workTitle: byLocal[i]!.animeTitle,
        ),
    ];
  }

  Map<int, List<DanmakuMatch>> _assignmentConflicts() {
    final byLocal = <int, List<DanmakuMatch>>{};
    for (final match in widget.state.searchResults) {
      final index = _assign[match.episodeId];
      if (!_selected.contains(match.episodeId) ||
          index == null ||
          index < 0 ||
          index >= widget.localTitles.length) {
        continue;
      }
      byLocal.putIfAbsent(index, () => []).add(match);
    }
    byLocal.removeWhere((_, matches) => matches.length < 2);
    return byLocal;
  }

  /// 底部动作按钮的排布规范：**内容宽 + 左对齐**（与搜索按钮同一条）
  ///
  /// # 为什么抽成函数而不是两处各写一个 `Align`
  /// ```text
  /// 规范要"一处可读、一处可改"：同一条版式规则散在两处时，
  /// 下一轮只会改到其中一处（搜索按钮窄了、动作按钮还通栏 —— 这正是本轮返工的原因）。
  /// ```
  bool get _anyLoading =>
      widget.state.searchLoading ||
      widget.pluginChannels.any((c) => c.loading);

  void _search() {
    final keyword = _keyword.text.trim();
    if (keyword.isEmpty || _anyLoading || _dispatching) {
      return;
    }
    setState(() {
      _selected.clear();
      _pluginSelected.clear();
      _assign.clear();
      _order.clear();
      _preview = false;
      _dispatching = true;
      _saveDraft();
    });
    if (_channelIndex == 0) {
      widget.onSearch(keyword);
      for (final ch in widget.pluginChannels) {
        widget.onPluginSearch?.call(ch.pluginId, keyword);
      }
    } else if (_channelIndex == 1) {
      widget.onSearch(keyword);
    } else {
      final pIdx = _channelIndex - 2;
      if (pIdx >= 0 && pIdx < widget.pluginChannels.length) {
        widget.onPluginSearch?.call(widget.pluginChannels[pIdx].pluginId, keyword);
      }
    }
  }

  String _matchMetaLine(DanmakuMatch m) {
    final parts = <String>[
      if (m.typeDescription.trim().isNotEmpty) m.typeDescription.trim(),
      if (m.year != null) '${m.year}',
      if (m.episodeCount != null && m.episodeCount! > 0)
        '共${m.episodeCount}集',
    ];
    return parts.join(' · ');
  }

  String _pluginCandidateKey(PluginDanmakuCandidate c) =>
      '${c.workId}|${c.episodeId}|${c.episodeTitle}';

  String _pluginCandidateTitle(PluginDanmakuCandidate c) {
    final work = c.workTitle.trim();
    final ep = c.episodeTitle.trim().isNotEmpty
        ? c.episodeTitle.trim()
        : (c.episodeNumber != null ? '第${c.episodeNumber}集' : '');
    if (work.isEmpty && ep.isEmpty) return c.episodeId;
    if (work.isEmpty) return ep;
    if (ep.isEmpty) return work;
    return '$work · $ep';
  }

  String _pluginCandidateMeta(PluginDanmakuCandidate c) {
    final typeText = c.typeDescription.trim().isNotEmpty
        ? c.typeDescription.trim()
        : c.mediaType.trim();
    final parts = <String>[
      if (typeText.isNotEmpty) typeText,
      if (c.year != null) '${c.year}',
      if (c.episodeCount != null && c.episodeCount! > 0)
        '共${c.episodeCount}集',
      if (c.source.trim().isNotEmpty) c.source.trim(),
    ];
    return parts.join(' · ');
  }

  Widget _queryBar() => Padding(
    key: const ValueKey('danmaku-search-group'),
    padding: const EdgeInsets.fromLTRB(Sp.x4, 0, Sp.x4, Sp.x3),
    child: Column(
      children: [
        Row(
          children: [
            Expanded(
              child: ui.TextField(
                semanticLabel: '弹幕搜索关键词',
                controller: _keyword,
                textInputAction: TextInputAction.search,
                onSubmitted: (_) => _search(),
                decoration: const InputDecoration(
                  labelText: '剧名或关键词',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: Sp.x2),
            ui.IconButton.filled(
              tooltip: '搜索弹幕',
              onPressed: _anyLoading || _dispatching ? null : _search,
              icon: const Icon(Icons.search),
            ),
          ],
        ),
        const SizedBox(height: Sp.x3),
        SettingsTabs(
          labels: [
            '全部',
            'dan-api ${widget.state.searchResults.length}',
            for (final ch in widget.pluginChannels)
              '${ch.name} ${ch.results.length}',
          ],
          selected: _channelIndex.clamp(0, 1 + widget.pluginChannels.length),
          onSelected: (index) => setState(() {
            _channelIndex = index;
            _saveDraft();
          }),
        ),
      ],
    ),
  );

  void _confirmBinding() {
    final selected = widget.state.searchResults
        .where((match) => _selected.contains(match.episodeId))
        .toList();
    if (!_preview ||
        widget.state.searchLoading ||
        widget.state.searchStale ||
        _assignmentConflicts().isNotEmpty ||
        batchBindConflicts(selected).isNotEmpty) {
      return;
    }
    final items = _planItems();
    if (items.isEmpty) return;
    if (widget.onBatchBindPlan != null) {
      widget.onBatchBindPlan!(items, items.first.workTitle);
    } else {
      widget.onBatchBind(selected);
    }
  }

  /// 热路径失败的**归因块**（零网络）—— 第 05 项复核修复 B 的接线点
  ///
  /// # 为什么这里可以直接用 [DanmakuProbeReport.fromDanmakuException]
  /// ```text
  /// 它是**纯函数**：只读 `DanmakuException` 里已有的字段
  /// （`resolvedAddress` / `statusCode` / `body`），不构造 transport、
  /// 不调 DoH、不看代理。
  /// ⇒ 放在 build 里随帧重算是安全的（不产生任何 I/O），
  ///   也不会把"搜索失败"变成一次网络往返。
  /// ```
  ///
  /// # 为什么必须接（而不是只画 `error.toString()`）
  /// ```text
  /// `toString()` 是**服务端/异常原文**，它不含归因：
  ///   · 本机 DNS 被劫持   ⇒ 原文说"服务没起来" ⇒ 用户去查服务（方向错）
  ///   · 解析与真值一致     ⇒ 原文也说"服务没起来" ⇒ 用户可能去改 DNS（更错）
  /// ⇒ 归因由 `DanmakuProbeReport` 给（单一文案源，与设置页同一份）。
  /// ```
  Widget _hotPathFailure(DanmakuException e) {
    final r = DanmakuProbeReport.fromDanmakuException(e);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          r.failure.title,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        Text(r.remedy, style: const TextStyle(fontSize: 12)),
        /*
         * ★ 原错误原因保留（归因是结论，原文是证据），凭据仅在展示时脱敏。
         * `test/zz_t1028_danmaku_search_page_test.dart:88` 用
         * `find.textContaining('dan-api 这一路超时') == findsOneWidget` 钉住
         * 「渠道失败原因必须透出」—— 那是第 11 项的验收原文。
         * ⇒ 这一行是它**唯一**的承载点（详情区那块同名文本在收起时是
         *   offstage，默认 finder 会跳过）。删了它会把别人的门禁弄红。
         */
        Text(
          PlaybackErrorText.forDisplay(e.toString()),
          style: const TextStyle(fontSize: 12),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final anyLoading = _anyLoading;
    final showDanApi = _channelIndex == 0 || _channelIndex == 1;
    final visiblePlugins = _channelIndex == 0
        ? widget.pluginChannels
        : (_channelIndex >= 2 &&
                  _channelIndex - 2 < widget.pluginChannels.length
              ? <DanmakuPluginSearchChannel>[
                  widget.pluginChannels[_channelIndex - 2],
                ]
              : const <DanmakuPluginSearchChannel>[]);
    final selected = s.searchResults
        .where((m) => _selected.contains(m.episodeId))
        .toList();
    final conflicts = batchBindConflicts(selected);
    final assignments = _assignmentConflicts();
    final items = _planItems();
    return AppDialogShell(
      title: (widget.workTitle == null || widget.workTitle!.trim().isEmpty)
          ? '搜索弹幕与绑定剧集'
          : '搜索弹幕 · ${widget.workTitle!.trim()}',
      fill: false,
      // Mapping rows need the shared wide-dialog size.
      width: 820,
      margin: const EdgeInsets.all(Sp.x4),
      scrollable: false,
      onClose: widget.onClose,
      footer: Padding(
        padding: const EdgeInsets.fromLTRB(Sp.x4, Sp.x2, Sp.x4, Sp.x3),
        child: Wrap(
          spacing: Sp.x2,
          runSpacing: Sp.x2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (widget.onBack != null)
              ui.IconButton(
                tooltip: '返回弹幕设置',
                onPressed: widget.onBack,
                icon: const Icon(Icons.arrow_back),
              ),
            Text('已选 ${selected.length} 集'),
            ui.OutlinedButton(
              onPressed: selected.isEmpty || s.searchLoading || s.searchStale
                  ? null
                  : () {
                      setState(() {
                        _seedAssign();
                        _preview = true;
                        _channelIndex = 1;
                        _saveDraft();
                      });
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        final target = _previewAnchor.currentContext;
                        if (!mounted || !_preview || target == null) return;
                        // A preview must be visible before the user confirms it.
                        Scrollable.ensureVisible(target);
                      });
                    },
              child: const Text('预览批量绑定'),
            ),
            if (_preview)
              ui.FilledButton(
                onPressed:
                    conflicts.isNotEmpty ||
                        assignments.isNotEmpty ||
                        items.isEmpty ||
                        s.searchLoading ||
                        s.searchStale
                    ? null
                    : _confirmBinding,
                child: const Text('确认并交由播放器绑定'),
              ),
          ],
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _queryBar(),
          // Stale-result guidance remains visible above the scrolling content.
          if (!anyLoading && s.searchStale)
            Container(
              margin: const EdgeInsets.only(top: 8, bottom: 4),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0x55808080)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.info_outline, size: 18),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '结果已过期：播放内容或服务配置已变化，请重新搜索。',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          Expanded(
            child: SingleChildScrollView(
              key: const ValueKey('danmaku-search-results-scroll'),
              controller: _resultsScroll,
              /*
             * ★★★ 2026-10-28（N4-3 #9）：**左右必须对称、内容要吃到边**
             *
             * 改前（真机截图 `.probe/n4-3-layout/n4-3-wide-results.png`）：条目文字从
             * x≈170 起（左缩进 ~200），右侧空 ~260 —— 一条结果被挤在中间偏左的一条窄带里，
             * 而**同一页的输入框/按钮却是通栏**⇒ 三块内容的左右边界各不相同。
             * 现在：整页统一 16 的水平内边距，条目行 `contentPadding: zero` 吃到边，
             * 于是"标题 / 输入组 / 条目行"三条边界对齐。
             */
              padding: const EdgeInsets.symmetric(
                horizontal: Sp.x4,
                vertical: Sp.x3,
              ),
              /*
             * ★ 为什么是 `SingleChildScrollView + Column`，不是 `ListView`
             * ```text
             * `ListView(children:)` 仍是**懒构建**：视口 + cacheExtent 之外的子项
             * **根本不在元素树里**。本页有两处依赖"能 ensureVisible 到页面下半截"的
             * 既有门禁（诊断区的补救按钮、预览区的确认按钮），页面一长就会
             * `find` 到 0 个元素 —— 那不是产品缺陷，是"没构建所以不存在"。
             * 本页内容量是**有界**的（一次搜索的候选 + 诊断区），全部构建没有性能问题；
             * 换成 `SingleChildScrollView` 后"滚得到 = 构建得出"，门禁与技术栈同义。
             * ```
             */
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.bindingEditor != null) ...[
                    widget.bindingEditor!,
                    const SizedBox(height: Sp.x3),
                  ],
                  if (anyLoading) const ui.LinearProgressIndicator(),
                  /*
               * ★★★ 2026-10-28（N4-3 #8）：**分组标题要有层级差 + 分隔线**
               *
               * 改前：`dan-api 剧集` 是默认字号的裸 Text，紧贴第一条结果 ⇒
               *   6 条结果读成一片，标题看起来像"第 0 条"。
               * 现在：标题加粗 + 上留白，并且**下面一条 Divider** 把它与条目分开。
               * ⚠️ 文案逐字不变（既有门禁按 `dan-api` 匹配分区标题）。
               */
                  if (showDanApi) ...[
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        'dan-api 剧集',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: Theme.of(context).colorScheme.onSurface,
                        ),
                      ),
                    ),
                    const ui.Divider(height: 12),
                    /*
               * ★★★ 2026-10-25（第 05 项复核修复 B）：**热路径的三档归因真接线**
               *
               * # 改前（复核查到的缺陷）
               * ```text
               * 这里只画 `s.searchError.toString()` —— 也就是 DanmakuException
               * 的 message 原文（"连不上弹幕服务（地址不通或服务没起来）"）。
               * ⇒ 而 `DanmakuProbeReport.fromDanmakuException` 写好了归因逻辑，
               *   却**零生产调用点**；注释里指的 `_searchResultBody` 在 lib/ 里
               *   根本不存在 ⇒ "热路径三档文案"从来没接上。
               * ```
               * # 现在
               * ```text
               * 走 `_hotPathFailure`：判据仍来自 `fromDanmakuException`
               * （**纯函数、零网络**：只用 exception 里已有的 resolvedAddress，
               *   DoH 只留在"用户主动点测试连接"那条路）。
               * ⇒ 劫持/一致/无法比较三档在搜索页就能看见，并且都指向正确动作。
               * ```
               */
                    if (s.searchError != null) _hotPathFailure(s.searchError!),
                    /*
               * ★★★ 2026-10-28（N4-3 #10）：**空态要给出下一步**
               *
               * # 改前是什么样（`.probe/n4-3-layout/n4-3-wide-empty.png`）
               * ```text
               * 没搜过时，这一块只有一条**灰色禁用**的「预览批量绑定」按钮，
               * 再往下 400px 全空 ⇒ 用户看到的是"这里什么都没有"，
               * 而不是"接下来该做什么"。
               * ```
               * # 为什么与下面那条 `dan-api 未找到匹配剧集` 分成两句
               * ```text
               * 这条 = **还没搜**（该怎么做）；下面那条 = **搜过了但没匹配**（没找到）。
               * 合成一句会把没搜过的人推去怀疑源里到底有没有内容。
               * ```
               */
                    if (!s.searchSearched &&
                        !s.searchLoading &&
                        !s.searchStale &&
                        s.searchError == null &&
                        s.searchResults.isEmpty)
                      const Text('尚未搜索', style: TextStyle(fontSize: 12)),
                    if (s.searchSearched &&
                        !s.searchLoading &&
                        !s.searchStale &&
                        s.searchError == null &&
                        s.searchResults.isEmpty)
                      const Text('dan-api 未找到匹配剧集'),
                    for (final match in s.searchResults)
                      /*
                 * ★★★ 2026-10-28（N4-3 #5/#6/#7）：条目行的三处改动
                 *
                 * # 改前（真机截图 `.probe/n4-3-layout/n4-3-wide-results.png`）
                 * ```text
                 * [封面][绑定当前集]  作品甲·第1集  ………700px………  [☐]
                 * ```
                 * · 每条都钉一个「绑定当前集」按钮（6 条 = 6 个同样的按钮，扫读全是噪声）
                 * · 复选框在最右（x≈1200），与文字相距 700+px ⇒ 眼手分离
                 * · 「对应本地 不绑定 ▾」没有描边 ⇒ 看起来像纯文本，不知道能点
                 *
                 * # 现在
                 * ```text
                 * [☐] 作品甲·第1集                       [封面][⋯]
                 *     渠道：dan-api · 对应本地 [第2集 ▾]
                 * ```
                 * · 复选框 `controlAffinity: leading` ⇒ 勾选与条目同一视觉组（#6）
                 * · 单条绑定收进 `⋯` 菜单；批量入口仍在下面、未动（#5）
                 * · 「对应本地」的下拉套一层描边容器、触达高度 ≥32（#7）
                 *
                 * # 为什么仍用 `CheckboxListTile` 而不是自制 Row
                 * ```text
                 * 既有 6 份门禁按 `find.byType(CheckboxListTile)` 驱动"点条目即勾选"。
                 * 换成自制 Row 会把"整行可点"从框架能力变成手写手势，还得同步改 6 份锚点
                 * —— 收益为零、风险全是回归。`CheckboxListTile` 本来就支持
                 * `controlAffinity.leading` + `secondary`（secondary 落在勾选框的**反侧**）。
                 * ```
                 */
                      ui.CheckboxListTile(
                        key: ValueKey<int>(match.episodeId),
                        mergeSemantics: false,
                        controlAffinity: ListTileControlAffinity.leading,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 4,
                        ),
                        value: _selected.contains(match.episodeId),
                        // 2026-10-26（Owner：只返回数字没有名字）：
                        // 一律显示"番剧名 · 第N集"，不再出现裸 #123456。
                        title: Text(_candidateTitle(match)),
                        /*
                   * ★★★ 2026-10-28（N4-3 #9 续）：**副标题占满整行**，把中段那块空洞吃掉
                   *
                   * # 改前（Lead 复核点名）
                   * ```text
                   * 「渠道：dan-api · 对应本地」在 x≈76..530 就结束了，下拉被 `Spacer`
                   * 推到 x≈1067 —— 中间 ~500px 是纯空白。读者会以为"这一行断成两截"：
                   * **标签在左、它的控件在右**，中间没有任何东西把它们连起来。
                   * ```
                   *
                   * # 取舍：选「副标题吃满 + 右侧控件靠右不变」（不选"行内 chip"）
                   * ```text
                   * ① 行内 chip 要把「对应本地」下拉**推进条目行的中间带**：
                   *    800 宽窗口下它的落点正好压住行的几何中心（实测 x≈335..407，
                   *    中心 400）—— 而"点条目本身选中"就靠那条中心线，
                   *    结果是"点中间没选中、弹出了个下拉"。
                   *    两害相权：要么牺牲整行可点（真行为），要么把既有门禁的点击点
                   *    从"整行"改成"点勾选框"（= 放宽判据）。两条都不接受。
                   * ② 所以改成：**副标题自己铺一条满宽的极浅底纹带**，标签在带子左端、
                   *    下拉在带子右端 —— 视觉上它是一条**连续的带子**而不是"文字+空洞+控件"；
                   *    右侧的封面/`⋯` 位置一格没动（仍靠右）。
                   * ③ 这条带子**不接手势**（`Container` 不是可点控件）⇒ 中心线仍是纯装饰，
                   *    "点整行选中"与既有 6 份门禁全部保持原样。
                   * ```
                   */
                        subtitle: Container(
                          key: ValueKey<String>(
                            'danmaku-subtitle-band-${match.episodeId}',
                          ),
                          width: double.infinity,
                          margin: const EdgeInsets.only(top: 4),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: Theme.of(context)
                                .colorScheme
                                .surfaceContainerHighest
                                .withValues(alpha: 0.35),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Row(
                            children: <Widget>[
                              // ★ 保留**逐字**的 '渠道：dan-api'：既有门禁用 find.text 精确匹配它
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text('渠道：dan-api'),
                                    if (_matchMetaLine(match).isNotEmpty)
                                      Text(
                                        _matchMetaLine(match),
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.onSurfaceVariant,
                                        ),
                                      ),
                                    const Text('对应本地'),
                                  ],
                                ),
                              ),
                              /*
                       * 下拉仍在带子的右端（`Spacer` 把它推到尽头）——
                       * 但它现在**在带子里**：中间那段不再是"空白"，而是同一条底纹。
                       */
                              _LocalPick(
                                candidateTitle: _candidateTitle(match),
                                value: _assign[match.episodeId] ?? -1,
                                titles: widget.localTitles,
                                onChanged: s.searchLoading || s.searchStale
                                    ? null
                                    : (v) => setState(() {
                                        _assign[match.episodeId] = v ?? -1;
                                        _preview = false;
                                        _saveDraft();
                                      }),
                              ),
                            ],
                          ),
                        ),

                        onChanged: s.searchLoading || s.searchStale
                            ? null
                            : (checked) => setState(() {
                                if (checked == true) {
                                  _selected.add(match.episodeId);
                                  _seedAssign();
                                } else {
                                  _selected.remove(match.episodeId);
                                  /*
                       * 2026-10-26（第 11 项复核）：**取消勾选时清掉这一条的映射**。
                       * 不清的后果：下拉框还显示"上次选过的第5集" ⇒ 用户以为它还有效，
                       * 而这一条其实已不在勾选集合里。重新勾选时应当回到**默认映射**，
                       * 不是上次的脏值。
                       */
                                  _assign.remove(match.episodeId);
                                  _order = <int>[];
                                }
                                _preview = false;
                                _saveDraft();
                              }),
                        secondary: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: 28,
                              height: 42,
                              child: match.cover.isEmpty
                                  ? const Icon(Icons.movie_outlined)
                                  : ClipRRect(
                                      borderRadius: BorderRadius.circular(4),
                                      child: coverImage(
                                        context,
                                        url: match.cover,
                                        layoutWidth: 28,
                                        layoutHeight: 42,
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, __, ___) =>
                                            const Icon(Icons.movie_outlined),
                                      ),
                                    ),
                            ),
                            /*
                     * ★ N4-3 #5：单条「绑定当前集」收进这里。
                     * `enabled` 只影响**菜单项**（置灰但菜单仍可打开）——
                     * 用户点开能看到"这个动作现在不可用"，比"点了没反应"清楚。
                     * 菜单本身仍可展开：禁用态下把整个按钮置灰会让用户以为界面坏了。
                     */
                            Builder(
                              builder: (anchor) => ui.IconButton(
                                key: ValueKey<String>(
                                  'danmaku-match-menu-${match.episodeId}',
                                ),
                                tooltip: '这条的更多操作：${_candidateTitle(match)}',
                                icon: const Icon(Icons.more_vert),
                                onPressed: () async {
                                  final box =
                                      anchor.findRenderObject() as RenderBox?;
                                  final overlay =
                                      Overlay.of(anchor).context
                                              .findRenderObject()
                                          as RenderBox?;
                                  if (box == null || overlay == null) return;
                                  final picked = await showAppMenu<String>(
                                    context: anchor,
                                    position: RelativeRect.fromRect(
                                      box.localToGlobal(
                                            Offset.zero,
                                            ancestor: overlay,
                                          ) &
                                          box.size,
                                      Offset.zero & overlay.size,
                                    ),
                                    items: [
                                      AppMenuItem(
                                        value: 'bind',
                                        label: '绑定当前集',
                                        enabled:
                                            !(s.searchLoading || s.searchStale),
                                      ),
                                    ],
                                  );
                                  if (!mounted ||
                                      picked != 'bind' ||
                                      widget.state.searchLoading ||
                                      widget.state.searchStale)
                                    return;
                                  widget.onPickMatch(match);
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    /*
               * ★★★ 2026-10-28（N4-3 #2 续）：**底部动作区与搜索按钮同一套规范**
               *
               * # 为什么还要改（Lead 复核后点名的残留）
               * ```text
               * 搜索按钮已经收窄到内容宽，但"预览批量绑定 / 确认并交由播放器绑定"
               * 仍是**通栏**（同等宽 1200+）⇒ 同一页里两条"按钮"规范不一致：
               * 一条是"按内容"，另一条是"按版面"。用户会把通栏那条读成"这一页的主按钮"，
               * 而它其实只是结果区的一个步骤。
               * ```
               * # 规范（与搜索按钮同一条）
               * ```text
               * 按钮宽 = 内容宽，左对齐到内容左边线；**只有输入类控件**（输入框）才吃满。
               * 例外保持原样：结果行里的 `⋯` 菜单是图标按钮、冲突里的「选择 xxx」是文本链接。
               * ```
               * ⚠️ 只包一层 `Align`：**不动** `onPressed` 的禁用条件、不动按钮文案、
               *    不动它在列表里的位置（空态引导 #10 与诊断区的高度因此一格没变）。
               */
                    if (_preview) ...[
                      Text(
                        '将匹配 ${items.length} / ${widget.localTitles.length} 集；未匹配 ${widget.localTitles.length - items.length} 集',
                        key: _previewAnchor,
                      ),
                      for (final conflict in assignments.entries)
                        Text(
                          '本地第${conflict.key + 1}集有多个候选，请修改对应集数。',
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      // 2026-10-26：预览行带名字，且**可拖动**（顺序 = 提交顺序）
                      ReorderableListView(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        buildDefaultDragHandles: true,
                        onReorder: (from, to) => setState(() {
                          final items = _planItems();
                          if (to > from) to -= 1;
                          final moved = items.removeAt(from);
                          items.insert(to, moved);
                          _order = <int>[
                            for (final it in items) it.episodeIndex,
                          ];
                          _saveDraft();
                        }),
                        children: <Widget>[
                          for (var i = 0; i < _planItems().length; i++)
                            Text(
                              _planItems()[i].displayName,
                              key: ValueKey<int>(_planItems()[i].episodeIndex),
                            ),
                        ],
                      ),
                      for (final conflict in conflicts.entries) ...[
                        Text('第${conflict.key}集有多个候选，请明确选择一个：'),
                        for (final candidate in conflict.value)
                          ui.TextButton(
                            onPressed: s.searchLoading || s.searchStale
                                ? null
                                : () => setState(() {
                                    /*
                       * 2026-10-26（冲突解决的回归修复）：**选完必须把映射也定下来**。
                       * 只改 `_selected` 不改 `_assign` 的后果：`_planItems()` 里
                       * 这条候选没有目标集 ⇒ 计划为空 ⇒ 确认按钮一直禁用（用户
                       * 明明选完了却不能提交）—— 这是三条既有门禁抓到的真回归。
                       * 目标集按**集号**定：本地标题里集号等于该冲突号的集。
                       */
                                    final no = conflict.key;
                                    var local = widget.localTitles.indexWhere(
                                      (t) => episodeNumberFrom(t) == no,
                                    );
                                    if (local < 0 &&
                                        no >= 1 &&
                                        no <= widget.localTitles.length) {
                                      local = no - 1;
                                    }
                                    _selected.removeAll(
                                      conflict.value.map((m) => m.episodeId),
                                    );
                                    _selected.add(candidate.episodeId);
                                    for (final m in conflict.value) {
                                      _assign.remove(m.episodeId);
                                    }
                                    if (local >= 0)
                                      _assign[candidate.episodeId] = local;
                                    _order = <int>[];
                                    _saveDraft();
                                  }),
                            child: Text(
                              '选择 ${candidate.label} (#${candidate.episodeId})',
                            ),
                          ),
                      ],
                    ],
                  ],
                  for (final ch in visiblePlugins) ...[
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${ch.name}（弹幕插件）',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: Theme.of(context).colorScheme.onSurface,
                              ),
                            ),
                          ),
                          if (widget.onPluginBatchBind != null &&
                              ch.results.isNotEmpty)
                            Builder(
                              builder: (context) {
                                final pickedKeys =
                                    _pluginSelected[ch.pluginId] ??
                                    const <String>{};
                                final chosen = ch.results
                                    .where(
                                      (c) => pickedKeys.contains(
                                        _pluginCandidateKey(c),
                                      ),
                                    )
                                    .toList();
                                final workTitle =
                                    (widget.workTitle ?? '').trim().isNotEmpty
                                    ? widget.workTitle!.trim()
                                    : _keyword.text.trim();
                                return ui.TextButton(
                                  onPressed: chosen.isEmpty || ch.loading
                                      ? null
                                      : () => widget.onPluginBatchBind!.call(
                                          ch.pluginId,
                                          chosen,
                                          workTitle,
                                        ),
                                  child: Text(
                                    chosen.isEmpty
                                        ? '批量绑定'
                                        : '批量绑定 (${chosen.length})',
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                    ),
                    const ui.Divider(height: 12),
                    if (ch.loading)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 8),
                        child: Text('正在搜索...', style: TextStyle(fontSize: 12)),
                      ),
                    if (ch.error != null && ch.error!.trim().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          PlaybackErrorText.forDisplay(ch.error!),
                          style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ),
                    if (!ch.searched &&
                        !ch.loading &&
                        ch.error == null &&
                        ch.results.isEmpty)
                      const Text('尚未搜索', style: TextStyle(fontSize: 12)),
                    if (ch.searched &&
                        !ch.loading &&
                        ch.error == null &&
                        ch.results.isEmpty)
                      Text('${ch.name} 未找到匹配剧集'),
                    for (final c in ch.results)
                      ui.CheckboxListTile(
                        key: ValueKey<String>(
                          'plugin-${ch.pluginId}-${_pluginCandidateKey(c)}',
                        ),
                        controlAffinity: ListTileControlAffinity.leading,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 4,
                        ),
                        value:
                            _pluginSelected[ch.pluginId]?.contains(
                              _pluginCandidateKey(c),
                            ) ??
                            false,
                        title: Text(_pluginCandidateTitle(c)),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('渠道：${ch.name}'),
                            if (_pluginCandidateMeta(c).isNotEmpty)
                              Text(
                                _pluginCandidateMeta(c),
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                        onChanged: ch.loading
                            ? null
                            : (checked) => setState(() {
                                final bucket = _pluginSelected.putIfAbsent(
                                  ch.pluginId,
                                  () => <String>{},
                                );
                                final key = _pluginCandidateKey(c);
                                if (checked == true) {
                                  bucket.add(key);
                                } else {
                                  bucket.remove(key);
                                }
                              }),
                        secondary: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: 28,
                              height: 42,
                              child: c.cover.trim().isEmpty
                                  ? const _ThumbPlaceholder()
                                  : ClipRRect(
                                      borderRadius: BorderRadius.circular(4),
                                      child: coverImage(
                                        context,
                                        url: c.cover,
                                        layoutWidth: 28,
                                        layoutHeight: 42,
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, __, ___) =>
                                            const _ThumbPlaceholder(),
                                      ),
                                    ),
                            ),
                            if (widget.onPluginPickCandidate != null) ...[
                              const SizedBox(width: 6),
                              ui.TextButton(
                                onPressed: ch.loading
                                    ? null
                                    : () => widget.onPluginPickCandidate!.call(
                                        ch.pluginId,
                                        c,
                                      ),
                                child: const Text('绑定当前集'),
                              ),
                            ],
                          ],
                        ),
                      ),
                  ],
                  const ui.Divider(),
                  ui.ExpansionTile(
                    title: const Text('请求与服务端详情'),
                    children: [
                      Text(
                        '请求状态：${s.loading
                            ? "正在获取弹幕"
                            : s.error != null
                            ? "获取失败"
                            : s.status.isEmpty
                            ? "尚无请求状态"
                            : s.status}',
                      ),
                      Text(
                        '搜索状态：${s.searchLoading
                            ? "正在搜索"
                            : s.searchStale
                            ? "结果已过期"
                            : s.searchError != null
                            ? "搜索失败"
                            : s.searchSearched
                            ? "搜索完成"
                            : "尚未搜索"}',
                      ),
                      const Text('服务端返回详情'),
                      for (final error in [s.error, s.searchError])
                        if (error != null) ...[
                          /*
                       * ★ 修复 B 的第二处接线：取弹幕失败（`s.error`）与
                       *   搜索失败（`s.searchError`）都先给**归因**，再给原文。
                       *   顺序与设置页一致（结论在前、证据在后）。
                       */
                          /*
                       * ⚠️ 这里**故意只画原文**，不再插入归因块（2026-10-25 实测）：
                       *   诊断区里加一块（标题+建议+原文）会把下面两个动作按钮
                       *   （「改用本机外部弹幕」「重新获取弹幕」）的中心点从
                       *   y=560 推到 y≈645，而 800x600 窗口的底边是 600
                       *   ⇒ 按钮落到视口外、`hitTestable()` 为 0，
                       *     实测把 `zz_t1028_danmaku_regressions_test` 的
                       *     「凭证补救动作真实可达」弄红。
                       * ⇒ 归因放在**列表层**（搜索失败那处 `_hotPathFailure`），
                       *   诊断区仍是"原文证据"，不再挤占可点区域。
                       */
                          SelectableText(
                            PlaybackErrorText.forDisplay(error.toString()),
                          ),
                          if (error.body.isNotEmpty)
                            SelectableText(
                              PlaybackErrorText.forDisplay(error.body),
                            ),
                          if (error.statusCode == 401 ||
                              error.statusCode == 403)
                            // 补救动作位于本诊断区，不再引用旧设置弹窗的请求节或凭证入口。
                            Text(
                              '这是凭证问题。可行的几步（按代价从低到高）：'
                              '${widget.onOpenLocal != null ? "点「改用本机外部弹幕」（免签名）。" : ""}'
                              '${widget.onReload != null ? "再点「重新获取弹幕」。" : ""}',
                            ),
                        ],
                      for (final ch in widget.pluginChannels)
                        if (ch.error != null && ch.error!.trim().isNotEmpty)
                          SelectableText(
                            '${ch.name}: ${PlaybackErrorText.forDisplay(ch.error!)}',
                          ),
                      if (widget.onOpenLocal != null)
                        ui.TextButton(
                          onPressed: widget.onOpenLocal,
                          child: const Text('改用本机外部弹幕'),
                        ),
                      if (widget.onReload != null)
                        ui.TextButton(
                          onPressed: s.loading ? null : widget.onReload,
                          child: const Text('重新获取弹幕'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Explicit local-episode selection; -1 remains the unbound sentinel.
class _LocalPick extends StatelessWidget {
  const _LocalPick({
    required this.candidateTitle,
    required this.value,
    required this.titles,
    required this.onChanged,
  });
  final String candidateTitle;
  final int value;
  final List<String> titles;
  final ValueChanged<int?>? onChanged;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: Semantics(
      label: '$candidateTitle，对应本地剧集',
      child: SettingsDropdown<int>(
        key: const ValueKey<String>('danmaku-local-pick'),
        value: value < -1 || value >= titles.length ? -1 : value,
        options: [
          const SettingsDropdownOption(-1, '不绑定'),
          for (var i = 0; i < titles.length; i++)
            SettingsDropdownOption(i, '第${i + 1}集'),
        ],
        onChanged: onChanged,
      ),
    ),
  );
}

/// 搜索条目封面加载失败时的暗底占位图标。
class _ThumbPlaceholder extends StatelessWidget {
  const _ThumbPlaceholder();

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(4),
    child: ColoredBox(
      color: Colors.black.withValues(alpha: 0.5),
      child: const Center(
        child: Icon(Icons.movie_outlined, size: 16, color: Colors.white24),
      ),
    ),
  );
}

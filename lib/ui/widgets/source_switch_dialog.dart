import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/device.dart';
import '../../core/douban_autoplay_resolver.dart';
import '../../core/ffi.dart' show SourinCore;
import '../../core/media_badge_formatter.dart';
import '../../core/provider_display.dart';
import '../../core/source_origin_display.dart';
import '../../core/sourin_api.dart';
import '../../core/title_match.dart';
import '../../core/work_search_cache.dart';
import '../../design/icons/app_icons.dart';
import '../home_page.dart' show kTvboxAggregateId;
import '../search_page.dart'
    show
        SearchContentKind,
        classifySearchEntryKind,
        sourceGroupOriginBadge,
        splitAggregateHit;
import '../player/episode_line_selection.dart';
import '../tokens.dart';
import '../tv/tv_focus_surface.dart';
import 'app_dialog_shell.dart';
import 'cover_image.dart';
import 'line_quality_builder.dart';
import 'miuix_controls.dart' as ui;
import 'overlay_motion.dart';

export '../../core/title_match.dart';

/// 测试注入口：替换"取候选源"那一段的取数来源
///
/// 参数：`(keyword, onEvent)`，`onEvent` 与真实 `searchAllStream` 的回调
/// **同签名同语义**（返回 false = 停止接收）。
@visibleForTesting
Future<void> Function(
  String keyword,
  bool Function(SearchStreamEvent ev) onEvent,
)?
debugSwitchSearchRunner;

/// 注册/注销上面的注入口（测试在 addTearDown 里复位为 null）
@visibleForTesting
void debugSetSwitchSearchRunner(
  Future<void> Function(
    String keyword,
    bool Function(SearchStreamEvent ev) onEvent,
  )?
  f,
) {
  debugSwitchSearchRunner = f;
  _clearActiveSwitchSearchSession();
  WorkSearchCache.clear(removeDisk: false);
}

/// 保留原有候选组接口。弹窗按版本生成单条候选，不把聚合子站当作播放 provider。
class SwitchCandidate {
  SwitchCandidate({
    required this.provider,
    required this.providerName,
    required this.items,
    required this.score,
    this.measuredEpisodes,
    this.needsLogin = false,
  });

  final String provider;
  final String providerName;
  final List<MediaItem> items;
  final double score;
  final int? measuredEpisodes;
  final bool needsLogin;

  bool get likely => score >= 0.42;
  MediaItem? get _item => items.firstOrNull;
  String get _nativeId => items.first.id.substring(provider.length + 1);
  late final String _source = SourceQualityCache.availabilityKeyForProvider(
    provider,
    _item?.id ?? '',
  );
  late final int _episodes =
      measuredEpisodes ?? (_item == null ? 0 : extractEpisodeCountHint(_item!));
  late final bool _videoMusic =
      _item != null &&
      classifySearchEntryKind(
            provider: provider,
            sourceName: providerName,
            item: _item!,
          ) ==
          SearchContentKind.videoMusic;
  late final List<String?> _hints = [_item?.note, ...?_item?.badges];
}

/// 与搜索结果共用整批集数上限；实测集数替代搜索备注，不改动共享缓存中的原始条目。
List<SwitchCandidate> rankSwitchCandidates(
  List<SwitchCandidate> candidates, {
  String? keyword,
}) {
  final maxEpisodes = candidates.fold<int>(
    0,
    (n, c) => math.max(n, c._episodes),
  );
  double rank(SwitchCandidate c) {
    final item = c._item;
    if (keyword != null && item != null) {
      final measured = c.measuredEpisodes;
      if (measured == null) {
        return rankedMediaScore(
          keyword,
          item,
          maxEpisodes,
          provider: c.provider,
        );
      }
      return rankedMediaScore(
        keyword,
        item,
        maxEpisodes,
        measuredEpisodes: measured,
        provider: c.provider,
      );
    }
    final sim = c.score;
    final base = dualOverlapRankScore(
      sim,
      c._episodes,
      item?.category?.contains('电影') == true ? 1 : maxEpisodes,
    );
    final measured = item == null
        ? null
        : EntryQualityCache.recordOf(c.provider, item.id);
    final qualityRank = measured != null
        ? (measured.available ? 5 + measured.qualityTier : 0)
        : qualityTierForHeight(parseQualityHeightFromHints(c._hints));
    if (isSameWorkTitleScore(sim)) {
      return qualityRank * 2.0 + base;
    }
    return base * (1 + qualityRank / 100);
  }

  bool sameWorkOf(SwitchCandidate c) {
    final item = c._item;
    if (keyword != null && item != null) {
      return isSameWorkTitleScore(
        searchTitleScore(keyword, item.title, candidateYear: item.year),
      );
    }
    return isSameWorkTitleScore(c.score);
  }

  final scores = candidates.map(rank).toList(growable: false);
  final sameWorks = candidates.map(sameWorkOf).toList(growable: false);
  final indexed = candidates.indexed.toList();
  indexed.sort((left, right) {
    final a = left.$2;
    final b = right.$2;
    if (a._videoMusic != b._videoMusic) return a._videoMusic ? 1 : -1;
    if (sameWorks[left.$1] != sameWorks[right.$1]) {
      return sameWorks[left.$1] ? -1 : 1;
    }
    final webOnlyA = isWebOnlySourceHint(a.providerName);
    final webOnlyB = isWebOnlySourceHint(b.providerName);
    final playA = SourceQualityCache.playabilityRank(
      a._source,
      provider: a.provider,
      mediaId: a._item?.id,
      hints: a._hints,
      webOnly: webOnlyA,
      needsLogin: a.needsLogin,
    );
    final playB = SourceQualityCache.playabilityRank(
      b._source,
      provider: b.provider,
      mediaId: b._item?.id,
      hints: b._hints,
      webOnly: webOnlyB,
      needsLogin: b.needsLogin,
    );
    if (playA != playB) return playA.compareTo(playB);
    final scoreCmp = scores[right.$1].compareTo(scores[left.$1]);
    if (scoreCmp != 0) return scoreCmp;
    final qualityCmp = SourceQualityCache.compareRankedSource(
      a: a._source,
      b: b._source,
      providerA: a.provider,
      providerB: b.provider,
      mediaIdA: a._item?.id,
      mediaIdB: b._item?.id,
      hintsA: a._hints,
      hintsB: b._hints,
      webOnlyA: webOnlyA,
      webOnlyB: webOnlyB,
      needsLoginA: a.needsLogin,
      needsLoginB: b.needsLogin,
    );
    return qualityCmp != 0 ? qualityCmp : left.$1.compareTo(right.$1);
  });
  return [for (final item in indexed) item.$2];
}

/// 换源结果
class SwitchPick {
  const SwitchPick({
    this.year,
    required this.provider,
    required this.id,
    required this.title,
    required this.episodeIndex,
    required this.position,
    this.preferredSourceCode,
  });

  final String provider;
  final String id;
  final String title;
  final String? year;
  final int episodeIndex;
  final int position;
  final String? preferredSourceCode;
}

/// 跨源换源弹层。[currentMediaId] 为不含 provider 前缀的原生 ID。
Future<SwitchPick?> showSourceSwitchDialog(
  BuildContext context, {
  required String title,
  required String currentProvider,
  String? currentYear,
  String? currentProviderName,
  String? currentMediaId,
  int episodeIndex = 0,
  int position = 0,
}) {
  return showAppDialog<SwitchPick>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _SourceSwitchDialog(
      title: title,
      currentProvider: currentProvider,
      currentYear: currentYear,
      currentProviderName: currentProviderName,
      currentMediaId: currentMediaId,
      episodeIndex: episodeIndex,
      position: position,
    ),
  );
}

class _SourceSwitchDialog extends StatefulWidget {
  const _SourceSwitchDialog({
    required this.title,
    required this.currentProvider,
    required this.currentYear,
    this.currentProviderName,
    required this.currentMediaId,
    required this.episodeIndex,
    required this.position,
  });

  final String title;
  final String currentProvider;
  final String? currentYear;
  final String? currentProviderName;
  final String? currentMediaId;
  final int episodeIndex;
  final int position;

  @override
  State<_SourceSwitchDialog> createState() => _SourceSwitchDialogState();
}

final _punctuation = RegExp(r'[\s\p{P}]+', unicode: true);
String _compact(String title) =>
    title.toLowerCase().replaceAll(_punctuation, '');

// 画质和更新进度可随时间变化，不是同一片源上的不同配音或剪辑版本。
final _edition = RegExp(
  r'国语|粤语|英语|日语|韩语|双语|原声|中字|未删减|无删减|加长版|修复版|重制版|导演剪辑版|剧场版|电影版|动画版|真人版',
);
String _editionOf(MediaItem item) => _edition
    .allMatches([item.note, ...item.badges].whereType<String>().join(' '))
    .map((m) => m[0]!)
    .toSet()
    .join(' · ');

typedef _Hit = ({String provider, String name, MediaItem item});

class _SwitchSearchSession {
  _SwitchSearchSession({
    required this.keyword,
    required this.normalizedKeyword,
    required this.sourceFingerprint,
    required this.sourceRevision,
  });

  final String keyword;
  final String normalizedKeyword;
  final String? sourceFingerprint;
  final int sourceRevision;
  final List<SearchStreamEvent> events = <SearchStreamEvent>[];
  final SearchCacheWriteCollector collector = SearchCacheWriteCollector();

  bool completed = false;
  bool aborted = false;
  bool cancelled = false;
  bool keepAliveAfterPick = false;

  void Function(SearchStreamEvent ev)? _onEvent;
  VoidCallback? _onDone;

  bool matches(String normKeyword, String? fingerprint) =>
      !cancelled &&
      !completed &&
      normalizedKeyword == normKeyword &&
      sourceFingerprint == fingerprint &&
      sourceRevision == WorkSearchCache.sourceRevision;

  void attach({
    required void Function(SearchStreamEvent ev) onEvent,
    required VoidCallback onDone,
  }) {
    // 重新打开同一作品换源并复接后，若用户再次主动取消关闭，则允许正常中止。
    keepAliveAfterPick = false;
    _onEvent = onEvent;
    _onDone = onDone;
  }

  void detachForPick() {
    keepAliveAfterPick = true;
    _onEvent = null;
    _onDone = null;
  }

  void detachAndCancelIfUnpicked() {
    _onEvent = null;
    _onDone = null;
    if (!keepAliveAfterPick) {
      cancel();
    }
  }

  void cancel() {
    cancelled = true;
    keepAliveAfterPick = false;
    _onEvent = null;
    _onDone = null;
    if (identical(_activeSwitchSearchSession, this)) {
      _activeSwitchSearchSession = null;
    }
  }

  void start(
    Future<void> Function(
      String keyword,
      bool Function(SearchStreamEvent ev) onEvent,
    )
    runner,
  ) {
    unawaited(() async {
      try {
        await runner(keyword, (event) {
          if (cancelled) return false;
          if (event.kind == SearchEventKind.error) aborted = true;
          collector.record(event);
          if (event.kind == SearchEventKind.hit ||
              event.kind == SearchEventKind.miss) {
            events.add(event);
          }
          _onEvent?.call(event);
          return !cancelled;
        });
        if (!cancelled &&
            sourceFingerprint != null &&
            collector.shouldCache(cancelled: aborted)) {
          WorkSearchCache.put(
            keyword,
            collector.hitEvents,
            sourceFingerprint: sourceFingerprint!,
            expectedSourceRevision: sourceRevision,
          );
        }
      } catch (_) {
        aborted = true;
      } finally {
        completed = true;
        if (identical(_activeSwitchSearchSession, this)) {
          _activeSwitchSearchSession = null;
        }
        final done = _onDone;
        _onEvent = null;
        _onDone = null;
        if (!cancelled) {
          done?.call();
        }
      }
    }());
  }
}

_SwitchSearchSession? _activeSwitchSearchSession;

void _clearActiveSwitchSearchSession() {
  _activeSwitchSearchSession?.cancel();
  _activeSwitchSearchSession = null;
}

class _SourceSwitchDialogState extends State<_SourceSwitchDialog> {
  late final String _initialQuery = sanitizeSwitchSearchTitle(widget.title);
  late final _kw = TextEditingController(text: _initialQuery);
  late final _currentSource = SourceQualityCache.availabilityKeyForProvider(
    widget.currentProvider,
    widget.currentMediaId ?? '',
  );
  bool _searching = false;
  String _submittedTitle = '';
  int _searchRevision = 0;
  int _totalProviders = 0;
  final _settledProviders = <String>{};
  int get _settled => _settledProviders.length;
  DateTime? _cachedAt;
  Map<String, ProviderManifest> _providers = const {};
  final _hits = <String, _Hit>{};
  final _measuredEpisodes = <String, int>{};
  final _bestLineByItemId = <String, String>{};
  final _probed = <String>{};
  final _conflictingIds = <String>{};
  List<SwitchCandidate> _cards = const [];
  int _activeProbes = 0;
  bool _probeScheduled = false;
  bool _closed = false;
  bool _picked = false;
  _SwitchSearchSession? _attachedSession;

  @override
  void initState() {
    super.initState();
    unawaited(SourceOriginRegistry.refresh());
    unawaited(_loadCovers());
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _loadCovers() async {
    await WorkCoverCache.hydrate();
    if (mounted && !_closed && _cards.isNotEmpty) setState(() {});
  }

  bool _isExcludedProvider(String id) {
    final normalized = id.trim().toLowerCase();
    if (normalized.isEmpty ||
        isDemoProvider(normalized) ||
        CatalogOnlyProviderStore.contains(normalized)) {
      return true;
    }
    final manifest = _providers[id];
    if (manifest != null &&
        (!manifest.enabled || isCatalogOnlyProvider(manifest))) {
      return true;
    }
    final status = SourceAvailabilityStore.of(id)?.status;
    return status == SourceAvailabilityStatus.catalogOnly ||
        status == SourceAvailabilityStatus.demoReadonly;
  }

  @override
  void dispose() {
    _closed = true;
    final session = _attachedSession;
    _attachedSession = null;
    if (session != null) {
      if (_picked) {
        session.detachForPick();
      } else {
        session.detachAndCancelIfUnpicked();
      }
    }
    _kw.dispose();
    super.dispose();
  }

  bool _isCurrent(int revision) =>
      mounted && !_closed && revision == _searchRevision;

  void _handleSessionEvent(int revision, SearchStreamEvent event) {
    if (!_isCurrent(revision)) return;
    _recordEvent(event);
    if (event.kind == SearchEventKind.hit) {
      setState(_rankHits);
      _scheduleProbes();
    } else if (event.kind == SearchEventKind.miss) {
      setState(() {});
    }
  }

  Future<void> _run({bool forceRefresh = false}) async {
    if (!mounted || _closed) return;
    final kw = _kw.text.trim();
    final sameCachedQuery =
        _cachedAt != null &&
        WorkSearchCache.normalizeKey(_submittedTitle) ==
            WorkSearchCache.normalizeKey(kw);
    final revision = ++_searchRevision;
    final prevSession = _attachedSession;
    _attachedSession = null;
    if (prevSession != null) {
      prevSession.cancel();
    }
    setState(() {
      _submittedTitle = kw;
      _searching = kw.isNotEmpty;
      _cachedAt = null;
      _settledProviders.clear();
      _totalProviders = 0;
      _providers = const {};
      _hits.clear();
      _cards = const [];
      _measuredEpisodes.clear();
      _probed.clear();
      _conflictingIds.clear();
    });
    if (kw.isEmpty) return;

    var attached = false;
    try {
      final injected = debugSwitchSearchRunner;
      final String? fingerprint;
      if (injected == null) {
        final providers = await SourinApi.listProviders();
        if (!_isCurrent(revision)) return;
        fingerprint = WorkSearchCache.observeProviders(providers);
        _providers = {for (final p in providers) p.id: p};
        setState(() {
          _totalProviders = providers
              .where(
                (p) =>
                    p.id != kTvboxAggregateId &&
                    p.capabilities.search &&
                    !_isExcludedProvider(p.id),
              )
              .length;
        });
      } else {
        fingerprint = await WorkSearchCache.resolveSourceFingerprint();
      }
      if (!_isCurrent(revision)) return;
      final sourceRevision = WorkSearchCache.sourceRevision;
      final normKw = WorkSearchCache.normalizeKey(kw);
      final bypassCache = forceRefresh || sameCachedQuery;

      if (!bypassCache && fingerprint != null) {
        final cached = await WorkSearchCache.get(
          kw,
          sourceFingerprint: fingerprint,
        );
        if (!_isCurrent(revision)) return;
        if (cached != null) {
          for (final event in cached.events) {
            _recordEvent(event);
          }
          _cachedAt = cached.cachedAt;
          _rankHits();
          return;
        }
      }

      // 若上次选源切走时同一作品的搜索仍在后台进行，直接复接并重放已到达结果。
      final existing = _activeSwitchSearchSession;
      if (!bypassCache &&
          existing != null &&
          existing.matches(normKw, fingerprint)) {
        _attachedSession = existing;
        attached = true;
        for (final event in List<SearchStreamEvent>.of(existing.events)) {
          _recordEvent(event);
        }
        setState(_rankHits);
        _scheduleProbes();
        existing.attach(
          onEvent: (event) => _handleSessionEvent(revision, event),
          onDone: () {
            if (identical(_attachedSession, existing)) {
              _attachedSession = null;
            }
            if (_isCurrent(revision)) {
              setState(() => _searching = false);
              _scheduleProbes();
            }
          },
        );
        return;
      }

      // 切换到不同作品或用户显式重搜时，取消残留后台会话，避免无效网络请求。
      if (existing != null) {
        existing.cancel();
      }

      // 缓存完整搜索事件，排当前源、版本去重和实测集数只作用于本次弹窗。
      final session = _SwitchSearchSession(
        keyword: kw,
        normalizedKeyword: normKw,
        sourceFingerprint: fingerprint,
        sourceRevision: sourceRevision,
      );
      _activeSwitchSearchSession = session;
      _attachedSession = session;
      attached = true;
      session.attach(
        onEvent: (event) => _handleSessionEvent(revision, event),
        onDone: () {
          if (identical(_attachedSession, session)) {
            _attachedSession = null;
          }
          if (_isCurrent(revision)) {
            setState(() => _searching = false);
            _scheduleProbes();
          }
        },
      );
      session.start(injected ?? SourinApi.searchAllStream);
    } catch (_) {
      // 单个搜索流中断时保留已到达的候选，不覆盖原有缓存。
      return;
    } finally {
      if (!attached && _isCurrent(revision)) {
        setState(() => _searching = false);
        _scheduleProbes();
      }
    }
  }

  // 重搜只改变检索词，不能通过删去年份或季号改变当前作品的身份。
  bool _matchesWork(MediaItem item, {MediaDetail? detail}) =>
      isExactWorkSwitchMatch(
        _initialQuery.isEmpty ? _submittedTitle : _initialQuery,
        item.title,
        targetYear: widget.currentYear,
        candidateYear: item.year,
        candidateDetail: detail,
      );

  void _recordEvent(SearchStreamEvent ev) {
    if (ev.kind != SearchEventKind.hit && ev.kind != SearchEventKind.miss) {
      return;
    }
    if (_isExcludedProvider(ev.provider)) return;
    _settledProviders.add(ev.provider);
    if (ev.kind == SearchEventKind.hit) {
      for (final group in splitAggregateHit(ev)) {
        if (group.items.isEmpty) continue;
        final source = SourceQualityCache.availabilityKeyForProvider(
          group.provider,
          group.items.first.id,
        );
        if (_isExcludedProvider(source)) continue;
        final name = _providers[source]?.name ?? group.name;
        for (final item in group.items) {
          if (!item.id.startsWith('${group.provider}:') ||
              item.id.length <= group.provider.length + 1 ||
              item.title.trim().isEmpty) {
            continue;
          }
          WorkCoverCache.remember(
            provider: group.provider,
            id: item.id.substring(group.provider.length + 1),
            title: item.title,
            year: item.year,
            cover: item.cover,
          );
          // 缺少当前子站身份时仍排除整个当前聚合，直连与聚合包装也不能切回同一子站。
          if (source == _currentSource ||
              (group.provider == widget.currentProvider &&
                  (_currentSource == widget.currentProvider ||
                      source == group.provider))) {
            continue;
          }
          if (_conflictingIds.contains(item.id) || !_matchesWork(item)) continue;
          final old = _hits[item.id];
          if (old != null &&
              extractEpisodeCountHint(old.item) >
                  extractEpisodeCountHint(item)) {
            continue;
          }
          _hits[item.id] = (provider: group.provider, name: name, item: item);
        }
      }
    }
  }

  void _rankHits() {
    final candidates = <SwitchCandidate>[];
    for (final hit in _hits.values) {
      final item = hit.item;
      final source = SourceQualityCache.availabilityKeyForProvider(
        hit.provider,
        item.id,
      );
      candidates.add(
        SwitchCandidate(
          provider: hit.provider,
          providerName: hit.name,
          items: [item],
          score: searchTitleScore(_submittedTitle, item.title),
          measuredEpisodes: _measuredEpisodes[item.id],
          needsLogin: SourceAvailabilityStore.of(source)?.status ==
              SourceAvailabilityStatus.loginRequired,
        ),
      );
    }
    // 同版只留排名最高的一条。后到的有封面、集数更全的命中仍可更新已展示卡片。
    final versions = <(String, String, String, String)>{};
    _cards = rankSwitchCandidates(candidates, keyword: _submittedTitle)
        .where((c) {
          final item = c.items.single;
          return versions.add((
            c._source,
            _compact(item.title),
            item.year?.trim() ?? '',
            _editionOf(item),
          ));
        })
        .toList(growable: false);
  }

  static const _maxProbes = 8;
  static const _concurrency = 3;
  static const _resolver = DoubanAutoPlayResolver();

  void _scheduleProbes() {
    if (_closed ||
        _probeScheduled ||
        _cards.isEmpty ||
        _probed.length >= _maxProbes) {
      return;
    }
    // ignore: invalid_use_of_visible_for_testing_member
    final detailRunner = DoubanAutoPlayResolver.debugDetailRunner;
    if (!SourinCore.isLoaded && detailRunner == null) {
      return;
    }
    _probeScheduled = true;
    // 合并一帧内抵达的源，只预检排序后实际出现在前排的候选。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _probeScheduled = false;
      _pumpProbes();
    });
  }

  void _pumpProbes() {
    if (!mounted || _closed) return;
    for (final c in _cards.take(_maxProbes)) {
      if (_activeProbes >= _concurrency || _probed.length >= _maxProbes) break;
      final id = c.items.single.id;
      if (_probed.contains(id) ||
          c.needsLogin ||
          c._videoMusic ||
          SourceQualityCache.isMarkedInvalid(c._source) ||
          hasWebOnlySourceHint([c.providerName, ...c._hints])) {
        continue;
      }
      _probed.add(id);
      _activeProbes++;
      unawaited(
        _probe(c, _searchRevision).whenComplete(() {
          _activeProbes--;
          _pumpProbes();
        }),
      );
    }
  }

  Future<void> _probe(SwitchCandidate c, int revision) async {
    final item = c.items.single;
    final provider = c.provider;
    final nativeId = c._nativeId;
    bool current() =>
        _isCurrent(revision) && _cards.any((v) => v.items.single.id == item.id);
    try {
      final detail = await _resolver.fetchDetail(provider, nativeId);
      if (!current()) return;
      if (!_matchesWork(_hits[item.id]!.item, detail: detail)) {
        _conflictingIds.add(item.id);
        _hits.remove(item.id);
        setState(_rankHits);
        return;
      }
      WorkCoverCache.remember(
        provider: provider,
        id: nativeId,
        title: item.title,
        year: workDetailYear(detail) ?? item.year,
        cover: detail.cover,
      );
      var episodes = detail.episodes;
      final lines = prioritizeLinesByQualityHint(
        detail.sources
            .expand((s) => s.flattened)
            .where((s) => s.code.trim().isNotEmpty),
        labelOf: (s) => '${s.title} ${s.code}',
        codeOf: (s) => s.code,
      );
      final extraLineEpisodes = <String, List<Episode>>{};
      final inlineFlags = <String>{
        for (final ep in episodes)
          if (ep.id.trim().isNotEmpty && (ep.flag?.trim().isNotEmpty ?? false))
            ep.flag!.trim(),
      };
      if (episodes.isEmpty && lines.isNotEmpty) {
        final fetchedLines = await Future.wait([
          for (final line in lines.take(6))
            () async {
              try {
                final list = await _resolver.fetchEpisodes(
                  provider,
                  nativeId,
                  line.code,
                );
                return (code: line.code.trim(), list: list);
              } catch (_) {
                return (code: line.code.trim(), list: const <Episode>[]);
              }
            }(),
        ]);
        if (!current()) return;
        for (final entry in fetchedLines) {
          if (entry.list.isEmpty) continue;
          extraLineEpisodes[entry.code] = entry.list;
          if (episodes.isEmpty) episodes = entry.list;
        }
      } else if (lines.length >= 2 && inlineFlags.length < 2) {
        final missingLines = lines
            .take(6)
            .where((l) => !inlineFlags.contains(l.code.trim()))
            .toList(growable: false);
        if (missingLines.isNotEmpty) {
          final fetchedLines = await Future.wait([
            for (final line in missingLines)
              () async {
                try {
                  final list = await _resolver.fetchEpisodes(
                    provider,
                    nativeId,
                    line.code,
                  );
                  return (code: line.code.trim(), list: list);
                } catch (_) {
                  return (code: line.code.trim(), list: const <Episode>[]);
                }
              }(),
          ]);
          if (!current()) return;
          for (final entry in fetchedLines) {
            if (entry.list.isNotEmpty) {
              extraLineEpisodes[entry.code] = entry.list;
            }
          }
        }
      }
      // 同一集跨线路会重复出现，取最长单线路的去重正片数，绝不累加。
      final byLine = <String, Map<String, Episode>>{};
      void collectLineEps(Iterable<Episode> list, {String? fallbackFlag}) {
        for (final ep in list) {
          if (ep.id.trim().isEmpty ||
              isNonFeatureClipTitle(ep.title, target: item.title)) {
            continue;
          }
          final rawFlag = ep.flag?.trim() ?? '';
          final flag = rawFlag.isNotEmpty ? rawFlag : (fallbackFlag ?? '');
          (byLine[flag] ??= {})[ep.id] = ep;
        }
      }
      collectLineEps(episodes);
      for (final entry in extraLineEpisodes.entries) {
        collectLineEps(entry.value, fallbackFlag: entry.key);
      }
      final longest = byLine.values.fold(
        <String, Episode>{},
        (a, b) => a.length >= b.length ? a : b,
      );
      if (longest.isNotEmpty) _measuredEpisodes[item.id] = longest.length;
      setState(_rankHits);
      final cachedEntry = EntryQualityCache.recordOf(provider, nativeId);
      if (cachedEntry?.available == true &&
          cachedEntry?.bestLineCode != null &&
          cachedEntry!.bestLineCode!.isNotEmpty) {
        _bestLineByItemId[item.id] = cachedEntry.bestLineCode!;
        return;
      }
      if (!current() || longest.isEmpty) {
        return;
      }
      final index = (widget.episodeIndex - 1).clamp(0, longest.length - 1);
      final episode = longest.values.elementAt(index);
      final flag = episode.flag?.trim() ?? '';
      LineQualityReading? bestReading;
      String? bestFlag;
      if (flag.isEmpty && extraLineEpisodes.isEmpty) {
        // ignore: invalid_use_of_visible_for_testing_member
        final injected = LineQualityBuilder.debugProbeRunner;
        if (!SourinCore.isLoaded && injected == null) return;
        final probe = injected ?? SourinApi.probeLineQualities;
        bestReading = (await probe(provider, nativeId, {flag: episode.id}))[flag];
      } else {
        final explicitTargets = <String, String>{};
        final isSingleWork = longest.length == 1 && episodeOrdinal(episode.title) == null;
        final lineTitleByCode = <String, String>{
          for (final s in lines) s.code.trim(): s.title.trim(),
        };
        final orderedByLine = prioritizeLinesByQualityHint(
          byLine.entries,
          labelOf: (entry) =>
              '${lineTitleByCode[entry.key.trim()] ?? ''} ${entry.key}',
          codeOf: (entry) => entry.key,
        );
        for (final entry in orderedByLine) {
          final lineFlag = entry.key.trim();
          if (lineFlag.isEmpty || entry.value.isEmpty) continue;
          final lineList = entry.value.values.toList(growable: false);
          final matched = matchingEpisodeOnLine(episode, lineList) ??
              (isSingleWork && lineList.length == 1 ? lineList.single : null) ??
              (lineFlag == flag ? episode : null);
          if (matched != null && matched.id.trim().isNotEmpty) {
            explicitTargets[lineFlag] = matched.id.trim();
          }
        }
        final LineQualitySnapshot snapshot;
        if (explicitTargets.isNotEmpty) {
          snapshot = await LineQualityBuilder.probeExplicitLines(
            provider: provider,
            contentId: nativeId,
            episodeIdsByFlag: explicitTargets,
            timeout: const Duration(seconds: 8),
          );
        } else {
          final anchorFlag = flag.isNotEmpty ? flag : extraLineEpisodes.keys.first;
          final anchorEpisode = flag.isNotEmpty
              ? episode
              : Episode(
                  id: episode.id,
                  title: episode.title,
                  index: episode.index,
                  flag: anchorFlag,
                );
          snapshot = await LineQualityBuilder.probeSameEpisode(
            provider: provider,
            contentId: nativeId,
            episodes: episodes,
            current: anchorEpisode,
            extraLineEpisodes: extraLineEpisodes.isEmpty ? null : extraLineEpisodes,
            timeout: const Duration(seconds: 8),
          );
        }
        var bestHeight = 0;
        var bestLatency = 0x7fffffff;
        for (final entry in snapshot.readings.entries) {
          final r = entry.value;
          if (r.failed || r.height <= 0) continue;
          final h = normalizeVideoHeight(height: r.height);
          final lat = r.latencyMs > 0 ? r.latencyMs : 0x7fffffff;
          if (h > bestHeight || (h == bestHeight && lat < bestLatency)) {
            bestHeight = h;
            bestLatency = lat;
            bestReading = r;
            bestFlag = entry.key.trim().isEmpty ? null : entry.key.trim();
          }
        }
      }
      if (!current() ||
          bestReading == null ||
          bestReading.failed ||
          bestReading.height <= 0) {
        return;
      }
      if (bestFlag != null && bestFlag.isNotEmpty) {
        _bestLineByItemId[item.id] = bestFlag;
      }
      final latency = bestReading.latencyMs > 0 ? bestReading.latencyMs : null;
      EntryQualityCache.recordMeasured(
        provider,
        nativeId,
        height: bestReading.height,
        latencyMs: latency,
        bestLineCode: bestFlag,
      );
      SourceQualityCache.recordMeasuredHeight(
        c._source,
        height: bestReading.height,
        latencyMs: latency,
      );
      setState(_rankHits);
    } catch (_) {
      // 预检超时、无线路或核心不可用均不等于不可播放，保留搜索结果与已有画质。
      return;
    }
  }

  void _pick(SwitchCandidate c) {
    if (_closed ||
        !_cards.any((card) => card.items.single.id == c.items.single.id)) {
      return;
    }
    _picked = true;
    _attachedSession?.detachForPick();
    _attachedSession = null;
    final preferredLine =
        _bestLineByItemId[c.items.single.id] ??
        EntryQualityCache.recordOf(c.provider, c._nativeId)?.bestLineCode;
    Navigator.pop(
      context,
      SwitchPick(
        provider: c.provider,
        id: c._nativeId,
        title: c.items.single.title,
        year: workItemYear(c.items.single),
        episodeIndex: widget.episodeIndex,
        position: widget.position,
        preferredSourceCode: preferredLine,
      ),
    );
  }

  String get _resumeLabel {
    final parts = <String>[];
    if (widget.episodeIndex > 0) parts.add('第 ${widget.episodeIndex} 集');
    if (widget.position > 0) {
      final seconds = widget.position;
      String two(int value) => value.toString().padLeft(2, '0');
      parts.add(
        [
          if (seconds >= 3600) two(seconds ~/ 3600),
          two(seconds ~/ 60 % 60),
          two(seconds % 60),
        ].join(':'),
      );
    }
    return parts.isEmpty ? '' : '自动续播 ${parts.join(' · ')}';
  }

  Widget _status(ColorScheme colors) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: Radii.rFull,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Sp.x2, vertical: Sp.x1),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_searching) ...[
              SizedBox.square(
                dimension: Sp.x3,
                child: ui.CircularProgressIndicator(
                  key: const ValueKey('source-switch-searching'),
                  color: colors.onSurface,
                  strokeWidth: 2,
                ),
              ),
              const SizedBox(width: Sp.x1),
            ],
            Flexible(
              child: Text(
                _cachedAt != null
                    ? WorkSearchCache.formatAgeLabel(_cachedAt!)
                    : _searching && _totalProviders == 0
                    ? '搜索中…（已搜 $_settled 源）'
                    : _totalProviders > 0
                    ? '已搜 $_settled/$_totalProviders 源'
                    : '已搜 $_settled 源',
                key: _cachedAt == null
                    ? null
                    : const ValueKey<String>('source-switch-cache-age'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _controls(ColorScheme colors, bool compact) {
    final current = widget.currentProviderName?.trim() ?? '';
    final resume = _resumeLabel;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Sp.x4, 0, Sp.x4, Sp.x2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (resume.isNotEmpty || current.isNotEmpty || compact) ...[
            Row(
              children: [
                Expanded(
                  child: Text(
                    resume.isNotEmpty
                        ? resume
                        : current.isNotEmpty
                        ? '当前源：$current'
                        : '选择播放源',
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: colors.onSurfaceVariant,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (compact) Flexible(child: _status(colors)),
              ],
            ),
            const SizedBox(height: Sp.x2),
          ],
          Row(
            children: [
              Expanded(
                child: ui.TextField(
                  controller: _kw,
                  autofocus:
                      !Device.needsFocusRing && widget.title.trim().isEmpty,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _run(),
                  decoration: const InputDecoration(
                    hintText: '修改片名重新搜索',
                    isDense: true,
                    border: InputBorder.none,
                    prefixIcon: Icon(AppIcons.search, size: 18),
                  ),
                ),
              ),
              const SizedBox(width: Sp.x2),
              ui.FilledButton(
                onPressed: _searching
                    ? null
                    : () => _run(forceRefresh: _submittedTitle.isNotEmpty),
                child: Text(_submittedTitle.isEmpty ? '搜索' : '重搜'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final compact = MediaQuery.sizeOf(context).width < 440;
    final cards = _cards;
    final indexes = {
      for (final (i, c) in cards.indexed) ValueKey(c.items.single.id): i,
    };
    final controls = _controls(colors, compact);
    return PopScope<SwitchPick>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _closed = true;
      },
      child: AppDialogShell(
        title: '切换播放源',
        headerPadding: const EdgeInsets.fromLTRB(Sp.x4, Sp.x2, Sp.x2, Sp.x1),
        onClose: () => Navigator.pop(context),
        headerAction: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!compact)
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 156),
                child: _status(colors),
              ),
            ui.IconButton(
              key: const ValueKey<String>('source-switch-refresh'),
              tooltip: '重新检索片源',
              onPressed: _searching ? null : () => _run(forceRefresh: true),
              icon: Icon(
                AppIcons.refresh,
                size: 18,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ),
        scrollable: false,
        child: LayoutBuilder(
          builder: (context, bounds) {
            final short = bounds.maxHeight < 160;
            final list = CustomScrollView(
              key: ValueKey(_searchRevision),
              slivers: [
                if (short) SliverToBoxAdapter(child: controls),
                if (cards.isEmpty && !_searching)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Text(
                        _submittedTitle.isEmpty ? '请输入片名搜索其他源' : '没有找到其他源',
                        style: TextStyle(
                          fontSize: FontSizes.sm,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(
                    Sp.x3,
                    Sp.x1,
                    Sp.x3,
                    Sp.x2,
                  ),
                  sliver: SliverList.builder(
                    itemCount: cards.length,
                    findChildIndexCallback: (key) => indexes[key],
                    itemBuilder: (context, index) {
                      final c = cards[index];
                      return _SourceCard(
                        key: ValueKey(c.items.single.id),
                        candidate: c,
                        keyword: _submittedTitle,
                        onPick: () => _pick(c),
                      );
                    },
                  ),
                ),
              ],
            );
            if (short) return list;
            return Column(
              children: [
                controls,
                Expanded(child: list),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _SourceCard extends StatelessWidget {
  const _SourceCard({
    required super.key,
    required this.candidate,
    required this.keyword,
    required this.onPick,
  });

  final SwitchCandidate candidate;
  final String keyword;
  final VoidCallback onPick;

  Widget _thumbnail(BuildContext context) {
    final item = candidate.items.single;
    final covers = <String>{
      if (item.cover?.trim().isNotEmpty == true) item.cover!.trim(),
      ...WorkCoverCache.lookupAll(
        provider: candidate.provider,
        id: candidate._nativeId,
        title: item.title,
        year: item.year,
      ),
    }.toList(growable: false);
    Widget image(int index) {
      if (index >= covers.length) {
        return Icon(
          AppIcons.movie_outlined,
          size: 20,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        );
      }
      return coverImage(
        context,
        url: covers[index],
        layoutWidth: Sp.x8,
        layoutHeight: Sp.x12,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => image(index + 1),
      );
    }

    return SizedBox(
      width: Sp.x8,
      height: Sp.x12,
      child: ClipRRect(
        borderRadius: const BorderRadius.all(Radius.circular(Radii.xs)),
        child: image(0),
      ),
    );
  }

  String? get _quality {
    final entry = EntryQualityCache.recordOf(
      candidate.provider,
      candidate._nativeId,
    );
    if (entry?.available == true && entry!.maxHeight > 0) {
      return entry.badgeLabel;
    }
    final hinted = parseQualityHeightFromHints(candidate._hints);
    if (hinted > 0) return qualitySizeLabel(hinted);
    final source = SourceQualityCache.of(candidate._source);
    if (source?.available == true && source!.maxHeight > 0) {
      return qualitySizeLabel(source.maxHeight);
    }
    return null;
  }

  String? get _status {
    final item = candidate.items.single;
    if (candidate.measuredEpisodes == null) {
      final status = formatMediaStatusBadge(item);
      if (status != null) return status;
    }
    if (candidate._episodes == 1 && item.category?.contains('电影') == true) {
      return '电影';
    }
    return candidate._episodes > 0 ? '${candidate._episodes} 集' : null;
  }

  Widget _badge(ColorScheme colors, String label) => Container(
    padding: const EdgeInsets.symmetric(horizontal: Sp.x2, vertical: Sp.x1),
    decoration: BoxDecoration(
      color: colors.primaryContainer,
      borderRadius: Radii.rSm,
    ),
    child: Text(
      label,
      maxLines: 1,
      style: TextStyle(
        color: colors.onPrimaryContainer,
        fontSize: FontSizes.cap,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final item = candidate.items.single;
    final name = formatProviderDisplayName(
      candidate.providerName,
      providerId: candidate._source,
      includeRemark: true,
    );
    final edition = _editionOf(item);
    final qualifiers = [
      if (item.year?.trim().isNotEmpty == true) item.year!.trim(),
      if (edition.isNotEmpty) edition,
    ];
    final origin = sourceGroupOriginBadge(
      candidate.provider,
      candidate.items,
      leftGap: 0,
      maxWidth: 76,
    );
    final quality = _quality;
    final status = _status;
    final secondary = TextStyle(
      fontSize: FontSizes.cap,
      color: colors.onSurfaceVariant,
    );
    final tile = ui.InkWell(
      onTap: onPick,
      borderRadius: Radii.rSm,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: Sp.x3, vertical: Sp.x2),
        decoration: BoxDecoration(
          color: colors.surfaceContainerLow,
          borderRadius: Radii.rSm,
          border: Border.all(
            color: colors.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
        child: Row(
          children: [
            _thumbnail(context),
            const SizedBox(width: Sp.x2),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: Sp.x1,
                    runSpacing: Sp.x1,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        qualifiers.isEmpty
                            ? name
                            : '$name (${qualifiers.join(' · ')})',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeights.semibold,
                          fontSize: FontSizes.sm,
                          color: colors.onSurface,
                        ),
                      ),
                      if (origin != null) origin,
                    ],
                  ),
                  if (_compact(item.title) != _compact(keyword))
                    Text(
                      item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: secondary,
                    ),
                ],
              ),
            ),
            if (quality != null || candidate.needsLogin || status != null) ...[
              const SizedBox(width: Sp.x2),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 108),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Wrap(
                      spacing: Sp.x1,
                      runSpacing: Sp.x1,
                      alignment: WrapAlignment.end,
                      children: [
                        if (quality != null) _badge(colors, quality),
                        if (candidate.needsLogin) _badge(colors, '需登录'),
                      ],
                    ),
                    if (status != null)
                      Text(
                        status,
                        style: secondary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: Sp.x2),
      child: Device.needsFocusRing
          ? TvFocusSurface(
              onActivate: onPick,
              excludeChildFocus: true,
              scaleOnFocus: false,
              borderRadius: Radii.rSm,
              child: tile,
            )
          : tile,
    );
  }
}

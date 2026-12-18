import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/device.dart';
import '../../core/douban_autoplay_resolver.dart';
import '../../core/provider_display.dart';
import '../../core/source_origin_display.dart';
import '../../core/sourin_api.dart';
import '../../core/title_match.dart';
import '../../core/work_search_cache.dart';
import '../../design/icons/app_icons.dart';
import '../home_page.dart' show kTvboxAggregateId;
import '../search_page.dart' show aggregateChildOf, sourceGroupPanBadge;
import '../tokens.dart';
import 'app_dialog_shell.dart';
import 'miuix_controls.dart' as ui;
import 'overlay_motion.dart';
import 'source_origin_badge.dart';

Future<void> Function(
  String keyword,
  bool Function(SearchStreamEvent ev) onEvent,
)?
_debugHomeSourcePickerSearchRunner;

@visibleForTesting
Future<void> Function(
  String keyword,
  bool Function(SearchStreamEvent ev) onEvent,
)?
get debugHomeSourcePickerSearchRunner => _debugHomeSourcePickerSearchRunner;

@visibleForTesting
set debugHomeSourcePickerSearchRunner(
  Future<void> Function(String keyword, bool Function(SearchStreamEvent ev) onEvent)? value,
) {
  _debugHomeSourcePickerSearchRunner = value;
  if (value == null) WorkSearchCache.clear(removeDisk: false);
}

Future<DoubanAutoPlayMatch?> showHomeSourcePickerDialog(
  BuildContext context, {
  required MediaItem item,
  String? preferProvider,
  String? preferProviderName,
  DoubanAutoPlayResolver resolver = const DoubanAutoPlayResolver(),
}) {
  return showAppDialog<DoubanAutoPlayMatch>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _HomeSourcePickerDialog(
      item: item,
      preferProvider: preferProvider,
      preferProviderName: preferProviderName,
      resolver: resolver,
    ),
  );
}

class _PickerCandidate {
  const _PickerCandidate({
    required this.key,
    required this.provider,
    required this.availabilityKey,
    required this.providerName,
    required this.mediaId,
    required this.rawItem,
    required this.title,
    required this.cover,
    required this.note,
    required this.year,
    required this.similarity,
    required this.arrivalOrder,
    required this.isPreferred,
  });

  final String key;
  final String provider;
  final String availabilityKey;
  final String providerName;
  final String mediaId;
  final MediaItem rawItem;
  final String title;
  final String? cover;
  final String? note;
  final String? year;
  final double similarity;
  final int arrivalOrder;
  final bool isPreferred;

  _PickerCandidate copyWith({
    String? providerName,
    MediaItem? rawItem,
    String? title,
    String? cover,
    String? note,
    String? year,
    double? similarity,
  }) {
    return _PickerCandidate(
      key: key,
      provider: provider,
      availabilityKey: availabilityKey,
      providerName: providerName ?? this.providerName,
      mediaId: mediaId,
      rawItem: rawItem ?? this.rawItem,
      title: title ?? this.title,
      cover: cover ?? this.cover,
      note: note ?? this.note,
      year: year ?? this.year,
      similarity: similarity ?? this.similarity,
      arrivalOrder: arrivalOrder,
      isPreferred: isPreferred,
    );
  }
}

class _HomeSourcePickerDialog extends StatefulWidget {
  const _HomeSourcePickerDialog({
    required this.item,
    required this.preferProvider,
    required this.preferProviderName,
    required this.resolver,
  });

  final MediaItem item;
  final String? preferProvider;
  final String? preferProviderName;
  final DoubanAutoPlayResolver resolver;

  @override
  State<_HomeSourcePickerDialog> createState() =>
      _HomeSourcePickerDialogState();
}

class _HomeSourcePickerDialogState extends State<_HomeSourcePickerDialog> {
  static const int _kMaxCandidatesPerSource = 3;

  late final TextEditingController _kwController = TextEditingController(
    text: widget.item.title,
  );

  bool _searching = false;
  int _searchRevision = 0;
  int _playRevision = 0;
  int _searchedSources = 0;
  int _arrivalCounter = 0;
  String _activeQuery = '';
  DateTime? _cachedAt;

  final Map<String, _PickerCandidate> _candidatesByKey =
      <String, _PickerCandidate>{};
  final Map<String, MediaDetail> _detailCache = <String, MediaDetail>{};
  final Map<String, String> _rowErrors = <String, String>{};
  final Set<String> _expandedKeys = <String>{};
  final Set<String> _loadingLinesKeys = <String>{};

  String? _playingKey;
  String? _playingLineCode;

  @override
  void initState() {
    super.initState();
    _activeQuery = widget.item.title.trim();
    _seedPreferredCandidate(_activeQuery);
    unawaited(SourceOriginRegistry.refresh());
    WidgetsBinding.instance.addPostFrameCallback((_) => _runSearch());
  }

  @override
  void dispose() {
    _cancelInFlight();
    _kwController.dispose();
    super.dispose();
  }

  void _cancelInFlight() {
    _searchRevision++;
    _playRevision++;
  }

  void _close() {
    _cancelInFlight();
    Navigator.of(context).pop();
  }

  static bool _isExcludedProvider(String providerId) {
    final normalized = providerId.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    if (isDemoProvider(normalized) || isDoubanProviderId(normalized)) {
      return true;
    }
    final status = SourceAvailabilityStore.of(providerId)?.status;
    return status == SourceAvailabilityStatus.catalogOnly ||
        status == SourceAvailabilityStatus.demoReadonly;
  }

  static (String, String) _splitMediaKey(
    String rawId,
    String fallbackProvider,
  ) {
    final trimmed = rawId.trim();
    final fallback = fallbackProvider.trim();
    final idx = trimmed.indexOf(':');
    if (idx <= 0 || idx + 1 >= trimmed.length) {
      return (fallback, trimmed);
    }
    final prefix = trimmed.substring(0, idx).trim();
    final rest = trimmed.substring(idx + 1).trim();
    if (fallback.isNotEmpty &&
        rest.startsWith('//') &&
        (prefix == 'http' || prefix == 'https')) {
      return (fallback, trimmed);
    }
    return (prefix, rest);
  }

  static String _availabilityKeyFor(String provider, String rawItemId) {
    if (provider == kTvboxAggregateId) {
      final child = aggregateChildOf(rawItemId);
      if (child != null && child.isNotEmpty) {
        return child;
      }
    }
    return provider;
  }

  static int _similarityTier(double score) {
    if (score >= 0.85) return 3;
    if (score >= 0.55) return 2;
    if (score >= 0.30) return 1;
    return 0;
  }

  static int _compareCandidates(_PickerCandidate a, _PickerCandidate b) {
    if (a.isPreferred != b.isPreferred) {
      return a.isPreferred ? -1 : 1;
    }
    final tierCmp = _similarityTier(
      b.similarity,
    ).compareTo(_similarityTier(a.similarity));
    if (tierCmp != 0) return tierCmp;
    final availCmp = SourceAvailabilityStore.comparePriority(
      a.availabilityKey,
      b.availabilityKey,
    );
    if (availCmp != 0) return availCmp;
    final simCmp = b.similarity.compareTo(a.similarity);
    if (simCmp != 0) return simCmp;
    return a.arrivalOrder.compareTo(b.arrivalOrder);
  }

  static String? _firstSourceCode(MediaDetail detail, Episode firstEpisode) {
    final flag = firstEpisode.flag?.trim();
    if (flag != null && flag.isNotEmpty) return flag;
    for (final source in detail.sources) {
      for (final flat in source.flattened) {
        final code = flat.code.trim();
        if (code.isNotEmpty) return code;
      }
    }
    return null;
  }

  static List<PlaySource> _extractLines(MediaDetail detail) {
    final lines = <PlaySource>[];
    final seenCodes = <String>{};
    for (final source in detail.sources) {
      for (final flat in source.flattened) {
        final code = flat.code.trim();
        if (code.isEmpty) continue;
        if (flat.hasNested && flat.count == 0) continue;
        if (seenCodes.add(code)) {
          lines.add(flat);
        }
      }
    }
    if (lines.isEmpty) {
      for (final source in detail.sources) {
        for (final flat in source.flattened) {
          final code = flat.code.trim();
          if (code.isNotEmpty && seenCodes.add(code)) {
            lines.add(flat);
          }
        }
      }
    }
    if (lines.isEmpty && detail.episodes.isNotEmpty) {
      final countsByFlag = <String, int>{};
      final flagOrder = <String>[];
      for (final ep in detail.episodes) {
        final flag = ep.flag?.trim();
        if (flag == null || flag.isEmpty) continue;
        if (!countsByFlag.containsKey(flag)) {
          flagOrder.add(flag);
        }
        countsByFlag[flag] = (countsByFlag[flag] ?? 0) + 1;
      }
      for (final flag in flagOrder) {
        lines.add(
          PlaySource(
            code: flag,
            title: flag,
            count: countsByFlag[flag] ?? 0,
          ),
        );
      }
    }
    return lines;
  }

  void _seedPreferredCandidate(String query) {
    final rawPrefer = widget.preferProvider?.trim() ?? '';
    if (rawPrefer.isEmpty) return;
    final (parsedProvider, mediaId) = _splitMediaKey(
      widget.item.id,
      rawPrefer,
    );
    final provider = rawPrefer;
    if (mediaId.isEmpty || _isExcludedProvider(provider)) return;
    final normalizedRawId =
        parsedProvider == provider && widget.item.id.contains(':')
            ? widget.item.id
            : '$provider:$mediaId';
    final availKey = _availabilityKeyFor(provider, normalizedRawId);
    if (_isExcludedProvider(availKey)) return;

    final explicitName = widget.preferProviderName?.trim();
    final displayName = formatProviderDisplayName(
      (explicitName != null && explicitName.isNotEmpty)
          ? explicitName
          : provider,
      providerId: availKey,
    );
    final title = widget.item.title.trim().isNotEmpty
        ? widget.item.title.trim()
        : query;
    final key = '$provider|$mediaId';
    _candidatesByKey[key] = _PickerCandidate(
      key: key,
      provider: provider,
      availabilityKey: availKey,
      providerName: displayName,
      mediaId: mediaId,
      rawItem: MediaItem(
        id: normalizedRawId,
        title: title,
        cover: widget.item.cover,
        note: widget.item.note,
        year: widget.item.year,
        category: widget.item.category,
        provider: provider,
        badges: widget.item.badges,
      ),
      title: title,
      cover: widget.item.cover,
      note: widget.item.note,
      year: widget.item.year,
      similarity: query.isEmpty ? 1.0 : titleSimilarity(query, title),
      arrivalOrder: -1,
      isPreferred: true,
    );
  }

  Future<void> _runSearch({bool forceRefresh = false}) async {
    if (!mounted) return;
    final kw = _kwController.text.trim();
    if (kw.isEmpty) return;
    final sameCachedQuery =
        _cachedAt != null &&
        WorkSearchCache.normalizeKey(_activeQuery) ==
            WorkSearchCache.normalizeKey(kw);
    final bypassCache = forceRefresh || sameCachedQuery;

    final revision = ++_searchRevision;
    bool isCurrent() => mounted && revision == _searchRevision;

    setState(() {
      _searching = true;
      _activeQuery = kw;
      _cachedAt = null;
      _searchedSources = 0;
      _arrivalCounter = 0;
      _candidatesByKey.clear();
      _rowErrors.clear();
      _expandedKeys.clear();
      _loadingLinesKeys.clear();
      if (kw == widget.item.title.trim()) {
        _seedPreferredCandidate(kw);
      }
    });

    final sourceFingerprint = await WorkSearchCache.resolveSourceFingerprint();
    if (!isCurrent()) return;
    final sourceRevision = WorkSearchCache.sourceRevision;

    if (!bypassCache && sourceFingerprint != null) {
      final cached = await WorkSearchCache.get(
        kw,
        sourceFingerprint: sourceFingerprint,
      );
      if (!isCurrent()) return;
      if (cached != null) {
        for (final ev in cached.events) {
          if (!isCurrent()) return;
          _handleSearchEvent(ev, kw);
        }
        if (isCurrent()) {
          setState(() {
            _cachedAt = cached.cachedAt;
            _searching = false;
          });
        }
        return;
      }
    }

    final collector = SearchCacheWriteCollector();
    var aborted = false;
    var completedNormally = false;
    bool onEvent(SearchStreamEvent ev) {
      if (!isCurrent()) {
        aborted = true;
        return false;
      }
      if (ev.kind == SearchEventKind.error) {
        aborted = true;
      } else {
        collector.record(ev);
      }
      _handleSearchEvent(ev, kw);
      if (!isCurrent()) {
        aborted = true;
        return false;
      }
      return true;
    }

    try {
      final runner =
          debugHomeSourcePickerSearchRunner ?? SourinApi.searchAllStream;
      await runner(kw, onEvent);
      if (!aborted && isCurrent()) {
        completedNormally = true;
      }
      if (completedNormally &&
          sourceFingerprint != null &&
          collector.shouldCache(cancelled: false)) {
        WorkSearchCache.put(
          kw,
          collector.hitEvents,
          sourceFingerprint: sourceFingerprint,
          expectedSourceRevision: sourceRevision,
        );
      }
    } catch (_) {
      aborted = true;
    } finally {
      if (isCurrent()) {
        setState(() => _searching = false);
      }
    }
  }

  void _handleSearchEvent(SearchStreamEvent ev, String query) {
    switch (ev.kind) {
      case SearchEventKind.hit:
        if (_isExcludedProvider(ev.provider)) return;
        final ranked = rankItemsByTitleDesc(query, ev.items);
        final perSourceCount = <String, int>{};

        for (final item in ranked) {
          final (provider, mediaId) = _splitMediaKey(item.id, ev.provider);
          if (provider.isEmpty ||
              mediaId.isEmpty ||
              _isExcludedProvider(provider)) {
            continue;
          }
          final availKey = _availabilityKeyFor(provider, item.id);
          if (_isExcludedProvider(availKey)) continue;

          final count = perSourceCount[availKey] ?? 0;
          if (count >= _kMaxCandidatesPerSource) continue;
          perSourceCount[availKey] = count + 1;

          final key = '$provider|$mediaId';
          final sim = titleSimilarity(query, item.title);
          final displayName = formatProviderDisplayName(
            ev.providerName.trim().isNotEmpty ? ev.providerName.trim() : provider,
            providerId: availKey,
          );
          final itemTitle = item.title.trim().isNotEmpty ? item.title.trim() : query;
          final existing = _candidatesByKey[key];
          if (existing != null) {
            if (existing.isPreferred) {
              _candidatesByKey[key] = existing.copyWith(
                providerName: existing.providerName.isNotEmpty
                    ? existing.providerName
                    : displayName,
                cover: (existing.cover?.trim().isNotEmpty ?? false)
                    ? existing.cover
                    : item.cover,
                note: (existing.note?.trim().isNotEmpty ?? false)
                    ? existing.note
                    : item.note,
                year: (existing.year?.trim().isNotEmpty ?? false)
                    ? existing.year
                    : item.year,
                similarity: math.max(existing.similarity, sim),
              );
            } else if (sim > existing.similarity) {
              _candidatesByKey[key] = existing.copyWith(
                providerName: displayName,
                rawItem: item,
                title: itemTitle,
                cover: item.cover ?? existing.cover,
                note: item.note ?? existing.note,
                year: item.year ?? existing.year,
                similarity: sim,
              );
            }
          } else {
            _candidatesByKey[key] = _PickerCandidate(
              key: key,
              provider: provider,
              availabilityKey: availKey,
              providerName: displayName,
              mediaId: mediaId,
              rawItem: item,
              title: itemTitle,
              cover: item.cover ?? widget.item.cover,
              note: item.note,
              year: item.year,
              similarity: sim,
              arrivalOrder: _arrivalCounter++,
              isPreferred: false,
            );
          }
        }

        setState(() {
          _searchedSources++;
        });
      case SearchEventKind.miss:
        if (_isExcludedProvider(ev.provider)) return;
        setState(() => _searchedSources++);
      case SearchEventKind.done:
      case SearchEventKind.error:
        break;
    }
  }

  Future<MediaDetail> _ensureDetail(_PickerCandidate candidate) async {
    final cached = _detailCache[candidate.key];
    if (cached != null) return cached;
    final detail = await widget.resolver.fetchDetail(
      candidate.provider,
      candidate.mediaId,
    );
    _detailCache[candidate.key] = detail;
    return detail;
  }

  Future<void> _toggleLines(_PickerCandidate candidate) async {
    if (_expandedKeys.contains(candidate.key)) {
      setState(() => _expandedKeys.remove(candidate.key));
      return;
    }

    setState(() {
      _expandedKeys.add(candidate.key);
      _rowErrors.remove(candidate.key);
    });

    if (_detailCache.containsKey(candidate.key) ||
        _loadingLinesKeys.contains(candidate.key)) {
      return;
    }

    final searchRev = _searchRevision;
    setState(() => _loadingLinesKeys.add(candidate.key));
    try {
      await _ensureDetail(candidate);
      if (!mounted || searchRev != _searchRevision) return;
      setState(() => _loadingLinesKeys.remove(candidate.key));
    } catch (e) {
      if (!mounted || searchRev != _searchRevision) return;
      setState(() {
        _loadingLinesKeys.remove(candidate.key);
        _expandedKeys.remove(candidate.key);
        _rowErrors[candidate.key] = _formatErrorMessage(
          e,
          fallback: '获取线路失败，请改选其他源',
        );
      });
    }
  }

  Future<void> _playDirect(_PickerCandidate candidate) async {
    final playRev = ++_playRevision;
    bool isActive() => mounted && playRev == _playRevision;

    setState(() {
      _playingKey = candidate.key;
      _playingLineCode = null;
      _rowErrors.remove(candidate.key);
    });

    try {
      final detail = await _ensureDetail(candidate);
      if (!isActive()) return;

      var episodes = detail.episodes
          .where((e) => e.id.trim().isNotEmpty)
          .toList(growable: false);
      String? sourceCode;

      if (episodes.isEmpty && detail.sources.isNotEmpty) {
        final triedCodes = <String>{};
        for (final source in detail.sources) {
          for (final flat in source.flattened) {
            final code = flat.code.trim();
            if (code.isEmpty || !triedCodes.add(code)) continue;
            try {
              final fetched = await widget.resolver.fetchEpisodes(
                candidate.provider,
                candidate.mediaId,
                code,
              );
              if (!isActive()) return;
              final valid = fetched
                  .where((e) => e.id.trim().isNotEmpty)
                  .toList(growable: false);
              if (valid.isNotEmpty) {
                episodes = valid;
                sourceCode = code;
                break;
              }
            } catch (_) {
              if (!isActive()) return;
            }
          }
          if (episodes.isNotEmpty) break;
        }
      }

      if (episodes.isEmpty) {
        if (!isActive()) return;
        setState(() {
          _playingKey = null;
          _playingLineCode = null;
          _rowErrors[candidate.key] = '未找到可播剧集，请改选其他源';
        });
        return;
      }

      final firstEpisode = episodes.first;
      sourceCode ??= _firstSourceCode(detail, firstEpisode);
      _popWithMatch(
        candidate: candidate,
        detail: detail,
        episodes: episodes,
        sourceCode: sourceCode,
      );
    } catch (e) {
      if (!isActive()) return;
      setState(() {
        _playingKey = null;
        _playingLineCode = null;
        _rowErrors[candidate.key] = _formatErrorMessage(
          e,
          fallback: '获取详情失败，请改选其他源',
        );
      });
    }
  }

  Future<void> _playWithLine(
    _PickerCandidate candidate,
    PlaySource line,
  ) async {
    final code = line.code.trim();
    if (code.isEmpty) return;

    final playRev = ++_playRevision;
    bool isActive() => mounted && playRev == _playRevision;

    setState(() {
      _playingKey = candidate.key;
      _playingLineCode = code;
      _rowErrors.remove(candidate.key);
    });

    try {
      final detail = await _ensureDetail(candidate);
      if (!isActive()) return;

      var episodes = detail.episodes
          .where((e) => e.id.trim().isNotEmpty && e.flag?.trim() == code)
          .toList(growable: false);

      if (episodes.isEmpty) {
        final fetched = await widget.resolver.fetchEpisodes(
          candidate.provider,
          candidate.mediaId,
          code,
        );
        if (!isActive()) return;
        final nonEmpty = fetched
            .where((e) => e.id.trim().isNotEmpty)
            .toList(growable: false);
        final matchedFlag = nonEmpty
            .where((e) => e.flag?.trim() == code)
            .toList(growable: false);
        episodes = matchedFlag.isNotEmpty ? matchedFlag : nonEmpty;
      }

      if (episodes.isEmpty) {
        if (!isActive()) return;
        setState(() {
          _playingKey = null;
          _playingLineCode = null;
          _rowErrors[candidate.key] = '线路「${line.label}」暂无可播剧集';
        });
        return;
      }

      _popWithMatch(
        candidate: candidate,
        detail: detail,
        episodes: episodes,
        sourceCode: code,
      );
    } catch (e) {
      if (!isActive()) return;
      setState(() {
        _playingKey = null;
        _playingLineCode = null;
        _rowErrors[candidate.key] = _formatErrorMessage(
          e,
          fallback: '加载线路「${line.label}」失败，请改选其他线路或源',
        );
      });
    }
  }

  void _popWithMatch({
    required _PickerCandidate candidate,
    required MediaDetail detail,
    required List<Episode> episodes,
    required String? sourceCode,
  }) {
    final firstEpisode = episodes.first;
    final resolvedTitle = detail.title.trim().isNotEmpty
        ? detail.title.trim()
        : candidate.title;
    Navigator.of(context).pop(
      DoubanAutoPlayMatch(
        provider: candidate.provider,
        providerName: candidate.providerName,
        mediaId: candidate.mediaId,
        title: resolvedTitle,
        cover: detail.cover ?? candidate.cover ?? widget.item.cover,
        detail: detail,
        episodeId: firstEpisode.id,
        episodeTitle: firstEpisode.title,
        sourceCode: sourceCode,
        episodes: episodes,
        episodeIndex: 0,
        streamCount: 1,
      ),
    );
  }

  static String _formatErrorMessage(Object error, {required String fallback}) {
    final raw = error.toString().trim();
    if (raw.isEmpty) return fallback;
    final cleaned = raw
        .replaceFirst(RegExp(r'^(Exception|StateError|FormatException):\s*'), '')
        .trim();
    if (cleaned.isEmpty || cleaned.length > 72) return fallback;
    return cleaned;
  }

  List<_PickerCandidate> _sortedCandidates() {
    final visible = _candidatesByKey.values
        .where(
          (c) =>
              !_isExcludedProvider(c.provider) &&
              !_isExcludedProvider(c.availabilityKey),
        )
        .toList(growable: false);
    visible.sort(_compareCandidates);
    return visible;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final titleText = widget.item.title.trim();

    return AppDialogShell(
      title: '选择播放源',
      subtitle: titleText.isNotEmpty ? '《$titleText》' : '按片名检索可用播放源',
      width: 620,
      maxHeight: 620,
      scrollable: false,
      onClose: _close,
      headerAction: ui.IconButton(
        key: const ValueKey<String>('home-source-picker-refresh'),
        tooltip: '重新检索播放源',
        onPressed: _searching ? null : () => _runSearch(forceRefresh: true),
        icon: Icon(AppIcons.refresh, size: 18, color: colors.onSurfaceVariant),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Sp.x6),
            child: Row(
              children: [
                Expanded(
                  child: ui.TextField(
                    controller: _kwController,
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => _runSearch(),
                    decoration: const InputDecoration(
                      hintText: '输入片名检索播放源',
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.all(Radius.circular(8)),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: Sp.x2),
                ui.FilledButton(
                  onPressed: _runSearch,
                  style: ui.FilledButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: Sp.x4,
                      vertical: Sp.x2,
                    ),
                  ),
                  child: Text(
                    _searching ? '重搜' : '搜索',
                    style: const TextStyle(letterSpacing: 0),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(Sp.x6, Sp.x2, Sp.x6, Sp.x2),
            child: ValueListenableBuilder<int>(
              valueListenable: SourceAvailabilityStore.revision,
              builder: (context, _, _) {
                final count = _sortedCandidates().length;
                return Row(
                  children: [
                    if (_searching) ...[
                      SizedBox(
                        width: 13,
                        height: 13,
                        child: ui.CircularProgressIndicator(
                          color: colors.primary,
                          strokeWidth: 2,
                        ),
                      ),
                      const SizedBox(width: Sp.x2),
                    ],
                    Expanded(
                      child: Text(
                        _searching
                            ? '正在搜索可用源…（已响应 $_searchedSources 个源，命中 $count 条）'
                            : '已找到 $count 条候选源',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: FontSizes.cap,
                          color: colors.onSurfaceVariant,
                          letterSpacing: 0,
                        ),
                      ),
                    ),
                    if (!_searching && _cachedAt != null) ...[
                      const SizedBox(width: Sp.x2),
                      Text(
                        WorkSearchCache.formatAgeLabel(_cachedAt!),
                        key: const ValueKey<String>('home-source-picker-cache-age'),
                        style: TextStyle(
                          fontSize: FontSizes.cap,
                          color: colors.onSurfaceVariant,
                          letterSpacing: 0,
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
          ),
          const ui.Divider(height: 1),
          Flexible(
            child: ValueListenableBuilder<int>(
              valueListenable: SourceAvailabilityStore.revision,
              builder: (context, _, _) {
                final candidates = _sortedCandidates();
                if (candidates.isEmpty) {
                  if (_searching) {
                    return Padding(
                      padding: const EdgeInsets.all(Sp.x8),
                      child: Center(
                        child: Text(
                          '正在检索「$_activeQuery」的可播放源…',
                          style: TextStyle(
                            fontSize: FontSizes.sm,
                            color: colors.onSurfaceVariant,
                            letterSpacing: 0,
                          ),
                        ),
                      ),
                    );
                  }
                  return Padding(
                    padding: const EdgeInsets.all(Sp.x8),
                    child: Center(
                      child: Text(
                        '未找到可用播放源，可修改片名后重试',
                        style: TextStyle(
                          fontSize: FontSizes.sm,
                          color: colors.onSurfaceVariant,
                          letterSpacing: 0,
                        ),
                      ),
                    ),
                  );
                }

                return ListView.separated(
                  clipBehavior: Clip.antiAlias,
                  padding: const EdgeInsets.fromLTRB(
                    Sp.x4,
                    Sp.x3,
                    Sp.x4,
                    Sp.x4,
                  ),
                  itemCount: candidates.length,
                  separatorBuilder: (_, _) => const SizedBox(height: Sp.x2),
                  itemBuilder: (context, index) {
                    final candidate = candidates[index];
                    final isExpanded = _expandedKeys.contains(candidate.key);
                    final isLoadingLines = _loadingLinesKeys.contains(
                      candidate.key,
                    );
                    final isPlayingDirect =
                        _playingKey == candidate.key &&
                        _playingLineCode == null;
                    final playingLine = _playingKey == candidate.key
                        ? _playingLineCode
                        : null;
                    final cachedDetail = _detailCache[candidate.key];
                    final lines = cachedDetail != null
                        ? _extractLines(cachedDetail)
                        : const <PlaySource>[];

                    return _CandidateRow(
                      candidate: candidate,
                      isExpanded: isExpanded,
                      isLoadingLines: isLoadingLines,
                      isPlayingDirect: isPlayingDirect,
                      playingLineCode: playingLine,
                      lines: lines,
                      hasDetailCache: cachedDetail != null,
                      errorMessage: _rowErrors[candidate.key],
                      onPlayDirect: () => _playDirect(candidate),
                      onToggleLines: () => _toggleLines(candidate),
                      onPickLine: (line) => _playWithLine(candidate, line),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _CandidateRow extends StatelessWidget {
  const _CandidateRow({
    required this.candidate,
    required this.isExpanded,
    required this.isLoadingLines,
    required this.isPlayingDirect,
    required this.playingLineCode,
    required this.lines,
    required this.hasDetailCache,
    required this.errorMessage,
    required this.onPlayDirect,
    required this.onToggleLines,
    required this.onPickLine,
  });

  final _PickerCandidate candidate;
  final bool isExpanded;
  final bool isLoadingLines;
  final bool isPlayingDirect;
  final String? playingLineCode;
  final List<PlaySource> lines;
  final bool hasDetailCache;
  final String? errorMessage;
  final VoidCallback onPlayDirect;
  final VoidCallback onToggleLines;
  final ValueChanged<PlaySource> onPickLine;

  String _subtitleText() {
    final parts = <String>[];
    final year = candidate.year?.trim() ?? '';
    final note = candidate.note?.trim() ?? '';
    if (year.isNotEmpty) parts.add(year);
    if (note.isNotEmpty) parts.add(note);
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;
    final rowBackground = candidate.isPreferred
        ? colors.primary.withValues(alpha: isDark ? 0.12 : 0.06)
        : colors.onSurface.withValues(alpha: isDark ? 0.04 : 0.03);
    final rowBorderColor = errorMessage != null
        ? colors.error.withValues(alpha: 0.65)
        : candidate.isPreferred
            ? colors.primary.withValues(alpha: 0.35)
            : colors.outlineVariant;
    final subtitle = _subtitleText();
    final availability = SourceAvailabilityStore.of(candidate.availabilityKey);

    return DecoratedBox(
      decoration: BoxDecoration(
        color: rowBackground,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: rowBorderColor, width: 1),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            LayoutBuilder(
              builder: (context, constraints) {
                final compactLayout = constraints.maxWidth < 430;
                final infoSection = _FocusableDialogTile(
                  onTap: isPlayingDirect ? null : onPlayDirect,
                  borderRadius: BorderRadius.circular(6),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(
                      Sp.x3,
                      Sp.x3,
                      Sp.x2,
                      Sp.x3,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: math.max(
                                  120,
                                  constraints.maxWidth - (compactLayout ? 40 : 210),
                                ),
                              ),
                              child: Text(
                                candidate.providerName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: FontSizes.sm,
                                  fontWeight: FontWeights.semibold,
                                  color: colors.onSurface,
                                  letterSpacing: 0,
                                ),
                              ),
                            ),
                            if (candidate.isPreferred)
                              _PreferredTag(colors: colors),
                            _OriginBadgeSlot(
                              providerId: candidate.availabilityKey,
                            ),
                            if (sourceGroupPanBadge(
                              candidate.availabilityKey,
                              <MediaItem>[candidate.rawItem],
                              gap: 0,
                            )
                                case final panBadge?)
                              panBadge,
                            if (availability != null)
                              _AvailabilityChip(
                                result: availability,
                                isDark: isDark,
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          candidate.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            fontWeight: FontWeights.regular,
                            color: colors.onSurface,
                            letterSpacing: 0,
                          ),
                        ),
                        if (subtitle.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: FontSizes.cap,
                              color: colors.onSurfaceVariant,
                              letterSpacing: 0,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                );

                final actionButtons = Padding(
                  padding: EdgeInsets.fromLTRB(
                    compactLayout ? Sp.x3 : Sp.x1,
                    compactLayout ? 0 : Sp.x2,
                    Sp.x3,
                    compactLayout ? Sp.x3 : Sp.x2,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: compactLayout
                        ? MainAxisAlignment.end
                        : MainAxisAlignment.start,
                    children: [
                      ui.OutlinedButton(
                        onPressed: onToggleLines,
                        style: ui.OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 32),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(6),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '线路',
                              style: TextStyle(
                                fontSize: FontSizes.cap,
                                color: colors.onSurface,
                                letterSpacing: 0,
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(
                              isExpanded
                                  ? AppIcons.expand_less
                                  : AppIcons.expand_more,
                              size: 16,
                              color: colors.onSurfaceVariant,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      ui.FilledButton(
                        onPressed: isPlayingDirect ? null : onPlayDirect,
                        style: ui.FilledButton.styleFrom(
                          minimumSize: const Size(0, 32),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(6),
                          ),
                        ),
                        child: isPlayingDirect
                            ? SizedBox(
                                width: 14,
                                height: 14,
                                child: ui.CircularProgressIndicator(
                                  color: colors.onPrimary,
                                  strokeWidth: 2,
                                ),
                              )
                            : const Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(AppIcons.play_arrow_rounded, size: 15),
                                  SizedBox(width: 2),
                                  Text(
                                    '直接播放',
                                    style: TextStyle(
                                      fontSize: FontSizes.cap,
                                      letterSpacing: 0,
                                    ),
                                  ),
                                ],
                              ),
                      ),
                    ],
                  ),
                );

                if (compactLayout) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      infoSection,
                      Align(
                        alignment: Alignment.centerRight,
                        child: actionButtons,
                      ),
                    ],
                  );
                }

                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(child: infoSection),
                    actionButtons,
                  ],
                );
              },
            ),
            if (isExpanded) ...[
              const ui.Divider(height: 1),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Sp.x3,
                  Sp.x2,
                  Sp.x3,
                  Sp.x3,
                ),
                child: _LinesSection(
                  isLoading: isLoadingLines,
                  lines: lines,
                  hasDetailCache: hasDetailCache,
                  playingLineCode: playingLineCode,
                  onPickLine: onPickLine,
                  onPlayDirect: onPlayDirect,
                ),
              ),
            ],
            if (errorMessage != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(Sp.x3, 0, Sp.x3, Sp.x2),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Icon(
                      AppIcons.error_outline,
                      size: 14,
                      color: colors.error,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        errorMessage!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: FontSizes.cap,
                          color: colors.error,
                          letterSpacing: 0,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _PreferredTag extends StatelessWidget {
  const _PreferredTag({required this.colors});

  final ColorScheme colors;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.primary.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: colors.primary.withValues(alpha: 0.4),
          width: 0.75,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        child: Text(
          '当前源',
          maxLines: 1,
          softWrap: false,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeights.semibold,
            color: colors.primary,
            height: 1.2,
            letterSpacing: 0,
          ),
        ),
      ),
    );
  }
}

class _OriginBadgeSlot extends StatelessWidget {
  const _OriginBadgeSlot({required this.providerId});

  final String providerId;

  @override
  Widget build(BuildContext context) {
    final pid = providerId.trim();
    if (pid.isEmpty) return const SizedBox.shrink();
    return ValueListenableBuilder<int>(
      valueListenable: SourceOriginRegistry.revision,
      builder: (context, _, _) {
        if (SourceOriginRegistry.originsOf(pid).isEmpty) {
          return const SizedBox.shrink();
        }
        return SourceOriginBadge.forProvider(
          pid,
          compact: true,
          maxWidth: 96,
        );
      },
    );
  }
}

class _AvailabilityChip extends StatelessWidget {
  const _AvailabilityChip({
    required this.result,
    required this.isDark,
  });

  final SourceAvailabilityResult result;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (Color dotColor, String label) = switch (result.status) {
      SourceAvailabilityStatus.available => (
        isDark ? const Color(0xFF4ADE80) : const Color(0xFF15803D),
        result.latencyMs != null ? '可用 · ${result.latencyMs} ms' : '可用',
      ),
      SourceAvailabilityStatus.loginRequired => (
        isDark ? const Color(0xFFFBBF24) : const Color(0xFFB45309),
        '需登录',
      ),
      SourceAvailabilityStatus.unavailable => (
        isDark ? const Color(0xFFF87171) : const Color(0xFFB91C1C),
        '不可用',
      ),
      SourceAvailabilityStatus.catalogOnly ||
      SourceAvailabilityStatus.demoReadonly => (
        colors.onSurfaceVariant,
        result.status.label,
      ),
    };

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(
            color: dotColor,
            shape: BoxShape.circle,
          ),
        ),
        const SizedBox(width: 4),
        Text(
          label,
          maxLines: 1,
          softWrap: false,
          style: TextStyle(
            fontSize: 11,
            color: dotColor,
            fontWeight: FontWeights.semibold,
            height: 1.2,
            letterSpacing: 0,
          ),
        ),
      ],
    );
  }
}

class _LinesSection extends StatelessWidget {
  const _LinesSection({
    required this.isLoading,
    required this.lines,
    required this.hasDetailCache,
    required this.playingLineCode,
    required this.onPickLine,
    required this.onPlayDirect,
  });

  final bool isLoading;
  final List<PlaySource> lines;
  final bool hasDetailCache;
  final String? playingLineCode;
  final ValueChanged<PlaySource> onPickLine;
  final VoidCallback onPlayDirect;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

    if (isLoading) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 13,
            height: 13,
            child: ui.CircularProgressIndicator(
              color: colors.primary,
              strokeWidth: 2,
            ),
          ),
          const SizedBox(width: Sp.x2),
          Text(
            '正在加载播放线路…',
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
              letterSpacing: 0,
            ),
          ),
        ],
      );
    }

    if (lines.isEmpty) {
      return Row(
        children: [
          Expanded(
            child: Text(
              hasDetailCache ? '该源仅提供默认线路' : '暂无线路信息',
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
                letterSpacing: 0,
              ),
            ),
          ),
          if (hasDetailCache)
            ui.OutlinedButton(
              onPressed: onPlayDirect,
              style: ui.OutlinedButton.styleFrom(
                minimumSize: const Size(0, 28),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(6),
                ),
              ),
              child: Text(
                '默认线路播放',
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurface,
                  letterSpacing: 0,
                ),
              ),
            ),
        ],
      );
    }

    return Wrap(
      spacing: Sp.x2,
      runSpacing: Sp.x2,
      children: [
        for (final line in lines)
          _LineChipButton(
            line: line,
            loading: playingLineCode == line.code.trim(),
            onTap: () => onPickLine(line),
          ),
      ],
    );
  }
}

class _FocusableDialogTile extends StatefulWidget {
  const _FocusableDialogTile({
    required this.onTap,
    required this.borderRadius,
    required this.child,
  });

  final VoidCallback? onTap;
  final BorderRadius borderRadius;
  final Widget child;

  @override
  State<_FocusableDialogTile> createState() => _FocusableDialogTileState();
}

class _FocusableDialogTileState extends State<_FocusableDialogTile> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final showRing = Device.needsFocusRing && _focused;
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: widget.borderRadius,
        border: showRing
            ? Border.all(color: colors.primary, width: 2)
            : null,
      ),
      child: ui.InkWell(
        onTap: widget.onTap,
        borderRadius: widget.borderRadius,
        onFocusChange: (hasFocus) {
          if (_focused != hasFocus) {
            setState(() => _focused = hasFocus);
          }
        },
        child: widget.child,
      ),
    );
  }
}

class _LineChipButton extends StatelessWidget {
  const _LineChipButton({
    required this.line,
    required this.loading,
    required this.onTap,
  });

  final PlaySource line;
  final bool loading;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ui.ChoiceChip(
      selected: loading,
      showCheckmark: false,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(6),
        side: BorderSide(
          color: loading ? colors.primary : colors.outlineVariant,
          width: 0.75,
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      onSelected: loading ? null : (_) => onTap(),
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (loading) ...[
            SizedBox(
              width: 12,
              height: 12,
              child: ui.CircularProgressIndicator(
                color: colors.onPrimary,
                strokeWidth: 2,
              ),
            ),
            const SizedBox(width: 6),
          ],
          Flexible(
            child: Text(
              line.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: loading ? colors.onPrimary : colors.onSurface,
                letterSpacing: 0,
              ),
            ),
          ),
          if (line.count > 0) ...[
            const SizedBox(width: 4),
            Text(
              '${line.count}集',
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: 11,
                color: loading
                    ? colors.onPrimary.withValues(alpha: 0.85)
                    : colors.onSurfaceVariant,
                letterSpacing: 0,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

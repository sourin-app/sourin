import 'dart:async';

import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';

import '../../core/clip_download.dart' show ClipDownloader;
import '../../core/playback_disk_cache.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import '../widgets/app_dialog_shell.dart';
import '../widgets/app_loading.dart';
import '../widgets/app_toast.dart';
import '../widgets/miuix_controls.dart' as ui;
import '../widgets/motion_prefs.dart';
import '../widgets/overlay_motion.dart';
import '../widgets/settings_sub_page.dart';

class PlaybackCacheMovieGroup {
  const PlaybackCacheMovieGroup({
    required this.title,
    required this.entries,
    required this.totalBytes,
  });

  final String title;
  final List<PlaybackCacheEntry> entries;
  final int totalBytes;

  int get episodeCount => entries.length;
}

/// 按规范化影片名聚合缓存条目，并默认按总占用体积降序排列。
List<PlaybackCacheMovieGroup> groupPlaybackCacheEntries(
  List<PlaybackCacheEntry> entries,
) {
  final buckets = <String, List<PlaybackCacheEntry>>{};
  for (final entry in entries) {
    final trimmed = entry.title.trim();
    final key = trimmed.isEmpty ? '未命名视频' : trimmed;
    buckets.putIfAbsent(key, () => <PlaybackCacheEntry>[]).add(entry);
  }
  final groups = buckets.entries
      .map((pair) {
        final items = List<PlaybackCacheEntry>.of(pair.value)
          ..sort((a, b) => b.bytes.compareTo(a.bytes));
        final totalBytes = items.fold<int>(0, (sum, e) => sum + e.bytes);
        return PlaybackCacheMovieGroup(
          title: pair.key,
          entries: List<PlaybackCacheEntry>.unmodifiable(items),
          totalBytes: totalBytes,
        );
      })
      .toList(growable: false)
    ..sort((a, b) {
      final cmp = b.totalBytes.compareTo(a.totalBytes);
      return cmp != 0 ? cmp : a.title.compareTo(b.title);
    });
  return groups;
}

/// 按影片分组的视频缓存二级管理页。
class PlaybackCacheManagePage extends StatefulWidget {
  const PlaybackCacheManagePage({
    super.key,
    this.initialSnapshot,
    this.onChanged,
  });

  final PlaybackCacheSnapshot? initialSnapshot;
  final VoidCallback? onChanged;

  @override
  State<PlaybackCacheManagePage> createState() =>
      _PlaybackCacheManagePageState();
}

class _PlaybackCacheManagePageState extends State<PlaybackCacheManagePage> {
  final TextEditingController _searchController = TextEditingController();
  final Set<String> _expandedTitles = <String>{};
  final Set<String> _selectedTitles = <String>{};

  PlaybackCacheSnapshot? _snapshot;
  String? _error;
  bool _busy = false;
  bool _multiSelect = false;
  bool _mutated = false;
  String _query = '';
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _snapshot = widget.initialSnapshot;
    if (_snapshot == null) {
      unawaited(_reload());
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final value = await PlaybackDiskCache.stats();
      if (!mounted || generation != _generation) return;
      final groups = groupPlaybackCacheEntries(value.entries);
      final validTitles = groups.map((g) => g.title).toSet();
      setState(() {
        _snapshot = value;
        _expandedTitles.retainAll(validTitles);
        _selectedTitles.retainAll(validTitles);
        if (groups.isEmpty) _multiSelect = false;
      });
    } catch (_) {
      if (!mounted || generation != _generation) return;
      setState(() => _error = '视频缓存列表暂不可用，请稍后重试');
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _busy = false);
      }
    }
  }

  List<PlaybackCacheMovieGroup> _allGroups() {
    final value = _snapshot;
    if (value == null) return const [];
    return groupPlaybackCacheEntries(value.entries);
  }

  List<PlaybackCacheMovieGroup> _filteredGroups(
    List<PlaybackCacheMovieGroup> all,
  ) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return all;
    return all
        .where((g) => g.title.toLowerCase().contains(q))
        .toList(growable: false);
  }

  void _toggleMultiSelect() {
    setState(() {
      _multiSelect = !_multiSelect;
      if (!_multiSelect) _selectedTitles.clear();
    });
  }

  void _toggleSelectTitle(String title) {
    setState(() {
      if (!_selectedTitles.add(title)) {
        _selectedTitles.remove(title);
      }
    });
  }

  void _toggleSelectAll(List<PlaybackCacheMovieGroup> visible) {
    final visibleTitles = visible.map((g) => g.title).toSet();
    final allSelected =
        visibleTitles.isNotEmpty && _selectedTitles.containsAll(visibleTitles);
    setState(() {
      if (allSelected) {
        _selectedTitles.removeAll(visibleTitles);
      } else {
        _selectedTitles.addAll(visibleTitles);
      }
    });
  }

  Future<bool> _confirmClear({
    required String title,
    required String detail,
  }) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AppDialogShell(
        title: title,
        subtitle: '仅清理可重新获取的视频缓存，不影响下载文件、收藏、历史和播放进度。',
        onClose: () => Navigator.of(dialog).pop(false),
        actions: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            ui.TextButton(
              onPressed: () => Navigator.of(dialog).pop(false),
              child: const Text('取消'),
            ),
            const SizedBox(width: Sp.x3),
            ui.FilledButton(
              onPressed: () => Navigator.of(dialog).pop(true),
              child: const Text('确认清理'),
            ),
          ],
        ),
        child: Text(detail),
      ),
    );
    return confirmed == true;
  }

  Future<void> _clearEntries({
    required List<PlaybackCacheEntry> entries,
    required String dialogTitle,
    required String dialogDetail,
    bool exitMultiSelectAfter = false,
  }) async {
    if (_busy || entries.isEmpty) return;
    final confirmed = await _confirmClear(
      title: dialogTitle,
      detail: dialogDetail,
    );
    if (!confirmed || !mounted || _busy) return;

    final generation = ++_generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    var freedBytes = 0;
    var skippedPinned = 0;
    var failedCount = 0;
    try {
      for (final entry in entries) {
        try {
          final res = await PlaybackDiskCache.clear(
            contentKey: entry.contentKey,
          );
          freedBytes += res.freedBytes;
          skippedPinned += res.skippedPinnedBlocks;
        } catch (_) {
          failedCount++;
        }
      }
      final updated = await PlaybackDiskCache.stats();
      if (!mounted || generation != _generation) return;
      final updatedGroups = groupPlaybackCacheEntries(updated.entries);
      final validTitles = updatedGroups.map((g) => g.title).toSet();
      setState(() {
        _snapshot = updated;
        _mutated = true;
        _expandedTitles.retainAll(validTitles);
        _selectedTitles.retainAll(validTitles);
        if (exitMultiSelectAfter || updatedGroups.isEmpty) {
          _multiSelect = false;
          _selectedTitles.clear();
        }
      });
      widget.onChanged?.call();
      final suffix = skippedPinned > 0 ? '，部分正在播放的缓存已保留' : '';
      final failSuffix = failedCount > 0 ? '（$failedCount 项清理失败）' : '';
      showAppToast(
        context,
        '已释放 ${ClipDownloader.humanBytes(freedBytes)}$suffix$failSuffix',
      );
    } catch (_) {
      if (!mounted || generation != _generation) return;
      showAppToast(context, '视频缓存暂未完成清理，请稍后重试');
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _clearGroup(PlaybackCacheMovieGroup group) => _clearEntries(
    entries: group.entries,
    dialogTitle: '清理影片缓存',
    dialogDetail:
        '将清理「${group.title}」的 ${group.episodeCount} 集缓存，预计释放 ${ClipDownloader.humanBytes(group.totalBytes)}。',
  );

  Future<void> _clearSingleEntry(
    PlaybackCacheMovieGroup group,
    PlaybackCacheEntry entry,
  ) {
    final epLabel = _episodeLabel(entry, group.episodeCount);
    return _clearEntries(
      entries: [entry],
      dialogTitle: '清理分集缓存',
      dialogDetail:
          '将清理「${group.title} · $epLabel」，预计释放 ${ClipDownloader.humanBytes(entry.bytes)}。',
    );
  }

  Future<void> _clearSelected(List<PlaybackCacheMovieGroup> allGroups) {
    final selected = allGroups
        .where((g) => _selectedTitles.contains(g.title))
        .toList(growable: false);
    if (selected.isEmpty) return Future<void>.value();
    final entries = <PlaybackCacheEntry>[
      for (final group in selected) ...group.entries,
    ];
    final totalBytes = selected.fold<int>(0, (sum, g) => sum + g.totalBytes);
    return _clearEntries(
      entries: entries,
      dialogTitle: '批量清理视频缓存',
      dialogDetail:
          '将清理选中的 ${selected.length} 部影片（共 ${entries.length} 集），预计释放 ${ClipDownloader.humanBytes(totalBytes)}。',
      exitMultiSelectAfter: true,
    );
  }

  static String _episodeLabel(PlaybackCacheEntry entry, int groupCount) {
    final ep = entry.episodeTitle.trim();
    if (ep.isNotEmpty) return ep;
    return groupCount <= 1 ? '正片 / 单集' : '默认分集';
  }

  bool _handleBack(BuildContext context) {
    if (_multiSelect) {
      setState(() {
        _multiSelect = false;
        _selectedTitles.clear();
      });
      return true;
    }
    Navigator.of(context).pop(_mutated);
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final allGroups = _allGroups();
    final filtered = _filteredGroups(allGroups);
    final totalEpisodes = allGroups.fold<int>(
      0,
      (sum, g) => sum + g.episodeCount,
    );
    final totalBytes = allGroups.fold<int>(0, (sum, g) => sum + g.totalBytes);
    final visibleTitles = filtered.map((g) => g.title).toSet();
    final allVisibleSelected =
        visibleTitles.isNotEmpty && _selectedTitles.containsAll(visibleTitles);
    final selectedCount = allGroups
        .where((g) => _selectedTitles.contains(g.title))
        .length;

    return SettingsSubPage(
      title: '视频缓存明细',
      subtitle: '按影片分组管理本地缓存，默认按占用体积从大到小排列',
      onBack: _handleBack,
      pinnedHeader: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ui.TextField(
            key: const ValueKey('playback-cache-search'),
            controller: _searchController,
            onChanged: (value) => setState(() => _query = value),
            decoration: InputDecoration(
              hintText: '搜索影片名',
              isDense: true,
              prefixIcon: const Icon(AppIcons.search, size: 18),
              suffixIcon: _query.isEmpty
                  ? null
                  : ui.IconButton(
                      tooltip: '清空搜索',
                      icon: const Icon(AppIcons.close, size: 18),
                      onPressed: () {
                        _searchController.clear();
                        setState(() => _query = '');
                      },
                    ),
            ),
          ),
          const SizedBox(height: Sp.x3),
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Text(
                _query.trim().isEmpty
                    ? '共 ${allGroups.length} 部影片（$totalEpisodes 集） · ${ClipDownloader.humanBytes(totalBytes)}'
                    : '匹配 ${filtered.length} / ${allGroups.length} 部影片',
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  color: colors.onSurfaceVariant,
                ),
              ),
              if (allGroups.isNotEmpty)
                Wrap(
                  spacing: Sp.x2,
                  runSpacing: Sp.x2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (_multiSelect) ...[
                      ui.TextButton(
                        key: const ValueKey('playback-cache-select-all'),
                        onPressed: _busy || filtered.isEmpty
                            ? null
                            : () => _toggleSelectAll(filtered),
                        child: Text(allVisibleSelected ? '取消全选' : '全选'),
                      ),
                      ui.FilledButton(
                        key: const ValueKey('playback-cache-delete-selected'),
                        onPressed: _busy || selectedCount == 0
                            ? null
                            : () => _clearSelected(allGroups),
                        child: Text('删除选中（$selectedCount）'),
                      ),
                      ui.OutlinedButton(
                        key: const ValueKey('playback-cache-exit-multiselect'),
                        onPressed: _busy ? null : _toggleMultiSelect,
                        child: const Text('完成'),
                      ),
                    ] else
                      ui.OutlinedButton(
                        key: const ValueKey('playback-cache-enter-multiselect'),
                        onPressed: _busy ? null : _toggleMultiSelect,
                        child: const Text('多选'),
                      ),
                  ],
                ),
            ],
          ),
        ],
      ),
      scrollBody: _buildBody(context, colors, allGroups, filtered),
    );
  }

  Widget _buildBody(
    BuildContext context,
    ColorScheme colors,
    List<PlaybackCacheMovieGroup> allGroups,
    List<PlaybackCacheMovieGroup> filtered,
  ) {
    if (_busy && _snapshot == null) {
      return const Center(
        child: Padding(padding: EdgeInsets.all(Sp.x8), child: AppLoading()),
      );
    }
    if (_error != null && _snapshot == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(Sp.x6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(AppIcons.error_outline, size: 36, color: colors.error),
              const SizedBox(height: Sp.x3),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: Sp.x4),
              ui.TextButton(onPressed: _reload, child: const Text('重试')),
            ],
          ),
        ),
      );
    }
    if (allGroups.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(Sp.x8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                AppIcons.movie_outlined,
                size: 40,
                color: colors.onSurfaceVariant,
              ),
              const SizedBox(height: Sp.x3),
              Text(
                '暂无视频缓存',
                style: TextStyle(
                  fontSize: FontSizes.base,
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: Sp.x1),
              Text(
                '观看视频时自动保存的缓存会按影片整理在这里',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (filtered.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(Sp.x8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                AppIcons.search_off,
                size: 36,
                color: colors.onSurfaceVariant,
              ),
              const SizedBox(height: Sp.x3),
              Text(
                '没有找到匹配的影片缓存',
                style: TextStyle(
                  fontSize: FontSizes.base,
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: Sp.x3),
              ui.TextButton(
                onPressed: () {
                  _searchController.clear();
                  setState(() => _query = '');
                },
                child: const Text('清空搜索'),
              ),
            ],
          ),
        ),
      );
    }

    return Stack(
      children: [
        ListView.separated(
          padding: EdgeInsets.only(bottom: Sp.bottomBarInset),
          itemCount: filtered.length,
          separatorBuilder: (_, _) => const SizedBox(height: Sp.x3),
          itemBuilder: (context, index) {
            final group = filtered[index];
            final expanded = _expandedTitles.contains(group.title);
            final selected = _selectedTitles.contains(group.title);
            return _MovieCacheGroupCard(
              group: group,
              expanded: expanded,
              multiSelect: _multiSelect,
              selected: selected,
              busy: _busy,
              onToggleExpand: () {
                setState(() {
                  if (!_expandedTitles.add(group.title)) {
                    _expandedTitles.remove(group.title);
                  }
                });
              },
              onToggleSelect: () => _toggleSelectTitle(group.title),
              onClearGroup: () => _clearGroup(group),
              onClearEntry: (entry) => _clearSingleEntry(group, entry),
            );
          },
        ),
        if (_busy)
          const Positioned(
            top: Sp.x2,
            right: Sp.x2,
            child: AppLoading(),
          ),
      ],
    );
  }
}

class _MovieCacheGroupCard extends StatelessWidget {
  const _MovieCacheGroupCard({
    required this.group,
    required this.expanded,
    required this.multiSelect,
    required this.selected,
    required this.busy,
    required this.onToggleExpand,
    required this.onToggleSelect,
    required this.onClearGroup,
    required this.onClearEntry,
  });

  final PlaybackCacheMovieGroup group;
  final bool expanded;
  final bool multiSelect;
  final bool selected;
  final bool busy;
  final VoidCallback onToggleExpand;
  final VoidCallback onToggleSelect;
  final VoidCallback onClearGroup;
  final ValueChanged<PlaybackCacheEntry> onClearEntry;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final duration = MotionPrefs.reduce(context) ? Duration.zero : Motion.fast;

    final titleColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ExcludeSemantics(
          child: Text(
            group.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: FontSizes.base,
              fontWeight: FontWeight.w600,
              color: colors.onSurface,
            ),
          ),
        ),
        const SizedBox(height: Sp.x1),
        Text(
          '${group.episodeCount} 集 · ${ClipDownloader.humanBytes(group.totalBytes)}',
          style: TextStyle(
            fontSize: FontSizes.sm,
            color: colors.onSurfaceVariant,
          ),
        ),
      ],
    );

    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: group.title,
      child: miuix.MiuixCard(
        key: ValueKey('playback-cache-group-${group.title}'),
        cornerRadius: Radii.md,
        insideMargin: EdgeInsets.zero,
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (multiSelect)
                ui.InkWell(
                  onTap: onToggleSelect,
                  child: Padding(
                    padding: const EdgeInsets.all(Sp.x3),
                    child: Row(
                      children: [
                        ui.Checkbox(
                          value: selected,
                          onChanged: busy ? null : (_) => onToggleSelect(),
                        ),
                        const SizedBox(width: Sp.x2),
                        Expanded(child: titleColumn),
                      ],
                    ),
                  ),
                )
              else
                Row(
                  children: [
                    Expanded(
                      child: ui.InkWell(
                        onTap: onToggleExpand,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(
                            Sp.x3,
                            Sp.x3,
                            Sp.x2,
                            Sp.x3,
                          ),
                          child: titleColumn,
                        ),
                      ),
                    ),
                    ui.TextButton(
                      key: ValueKey(
                        'playback-cache-group-clear-${group.title}',
                      ),
                      onPressed: busy ? null : onClearGroup,
                      child: const Text('清理'),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(right: Sp.x2),
                      child: ui.IconButton(
                        tooltip: expanded ? '收起分集' : '展开分集',
                        iconSize: 20,
                        padding: const EdgeInsets.all(6),
                        onPressed: onToggleExpand,
                        icon: Icon(
                          expanded
                              ? AppIcons.expand_less
                              : AppIcons.expand_more,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              AnimatedSize(
                duration: duration,
                curve: Motion.easeOut,
                child: expanded && !multiSelect
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const ui.Divider(height: 1),
                          for (var i = 0; i < group.entries.length; i++) ...[
                            if (i > 0)
                              const ui.Divider(
                                height: 1,
                                indent: Sp.x4,
                                endIndent: Sp.x4,
                              ),
                            _EpisodeCacheRow(
                              entry: group.entries[i],
                              episodeLabel: _PlaybackCacheManagePageState
                                  ._episodeLabel(
                                    group.entries[i],
                                    group.episodeCount,
                                  ),
                              busy: busy,
                              onClear: () => onClearEntry(group.entries[i]),
                            ),
                          ],
                        ],
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EpisodeCacheRow extends StatelessWidget {
  const _EpisodeCacheRow({
    required this.entry,
    required this.episodeLabel,
    required this.busy,
    required this.onClear,
  });

  final PlaybackCacheEntry entry;
  final String episodeLabel;
  final bool busy;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: episodeLabel,
      child: Padding(
        key: ValueKey('playback-cache-entry-${entry.contentKey}'),
        padding: const EdgeInsets.fromLTRB(Sp.x4, Sp.x2, Sp.x3, Sp.x2),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ExcludeSemantics(
                    child: Text(
                      episodeLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.sm,
                        color: colors.onSurface,
                      ),
                    ),
                  ),
                  Text(
                    ClipDownloader.humanBytes(entry.bytes),
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: Sp.x2),
            ui.TextButton(
              key: ValueKey('playback-cache-clear-${entry.contentKey}'),
              onPressed: busy ? null : onClear,
              child: const Text('清理'),
            ),
          ],
        ),
      ),
    );
  }
}

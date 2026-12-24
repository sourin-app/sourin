import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';

import '../../core/ffi.dart' show userErrorText;
import '../../core/source_origin_display.dart';
import '../../core/sourin_api.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import 'app_dialog_shell.dart';
import 'app_toast.dart';
import 'miuix_controls.dart' as ui;
import 'overlay_motion.dart';
import 'source_bar.dart' show sourceDisplayLabel;
import 'source_origin_badge.dart';

enum SourceAvailabilityFilter {
  all('全部'),
  available('可用'),
  unavailable('不可用'),
  loginRequired('需登录');

  const SourceAvailabilityFilter(this.label);
  final String label;
}

/// 打开示例源只读源码预览弹窗（使用 `SourinApi.readPlugin`）。
Future<void> showDemoSourceViewerDialog(
  BuildContext context, {
  String file = 'demo.js',
  String title = '示例源源码（仅查看）',
}) => showAppDialog<void>(
  context: context,
  builder: (_) => _DemoSourceViewerDialog(file: file, title: title),
);

/// 打开一键可用性检测弹窗，自动检测传入的源集合。
Future<void> showSourceAvailabilityDialog(
  BuildContext context, {
  required List<ProviderManifest> providers,
  List<SourceOrigin> origins = const [],
  required Future<void> Function() onMutated,
  Future<void> Function()? onViewDemoSource,
}) => showAppDialog<void>(
  context: context,
  builder: (_) => SourceAvailabilityDialog(
    providers: providers,
    origins: origins,
    onMutated: onMutated,
    onViewDemoSource: onViewDemoSource,
  ),
);

class SourceAvailabilityDialog extends StatefulWidget {
  const SourceAvailabilityDialog({
    super.key,
    required this.providers,
    this.origins = const [],
    required this.onMutated,
    this.onViewDemoSource,
  });

  final List<ProviderManifest> providers;
  final List<SourceOrigin> origins;
  final Future<void> Function() onMutated;
  final Future<void> Function()? onViewDemoSource;

  @override
  State<SourceAvailabilityDialog> createState() =>
      _SourceAvailabilityDialogState();
}

class _SourceAvailabilityDialogState extends State<SourceAvailabilityDialog> {
  late final Map<String, ProviderManifest> _providerById = {
    for (final p in widget.providers) p.id: p,
  };
  late final Map<String, bool> _enabledById = {
    for (final p in widget.providers)
      p.id: isDemoProvider(p.id) ? false : p.enabled,
  };

  List<SourceAvailabilityResult> _results = const [];
  SourceAvailabilityFilter _filter = SourceAvailabilityFilter.all;
  bool _checking = false;
  bool _applyingBatch = false;
  final Set<String> _togglingIds = <String>{};
  String? _error;
  int _checkEpoch = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_runCheck());
  }

  Future<void> _runCheck() async {
    final epoch = ++_checkEpoch;
    final ids = widget.providers.map((p) => p.id).toList(growable: false);
    setState(() {
      _checking = true;
      _error = null;
    });
    try {
      final fetched = await SourinApi.checkSourcesAvailability(ids: ids);
      if (!mounted || epoch != _checkEpoch) return;
      SourceAvailabilityStore.recordAll(fetched);
      final normalized = _orderResults(fetched);
      setState(() {
        _results = normalized;
        for (final item in normalized) {
          _enabledById[item.id] = isDemoProvider(item.id)
              ? false
              : (_enabledById[item.id] ?? item.enabled);
        }
        _checking = false;
      });
    } catch (e) {
      if (!mounted || epoch != _checkEpoch) return;
      setState(() {
        _error = userErrorText(e, fallback: '可用性检测失败，请稍后重试');
        _checking = false;
      });
    }
  }

  List<SourceAvailabilityResult> _orderResults(
    List<SourceAvailabilityResult> fetched,
  ) {
    final byId = <String, SourceAvailabilityResult>{
      for (final item in fetched) item.id: item,
    };
    final ordered = <SourceAvailabilityResult>[];
    for (final p in widget.providers) {
      final hit = byId.remove(p.id);
      if (hit != null) ordered.add(hit);
    }
    ordered.addAll(byId.values);
    return List<SourceAvailabilityResult>.unmodifiable(ordered);
  }

  bool _isCatalogOnlyItem(SourceAvailabilityResult item) {
    if (item.catalogOnly ||
        item.status == SourceAvailabilityStatus.catalogOnly) {
      return true;
    }
    final provider = _providerById[item.id];
    return provider != null && isCatalogOnlyProvider(provider);
  }

  bool _isDemoItem(SourceAvailabilityResult item) =>
      isDemoProvider(item.id) ||
      item.status == SourceAvailabilityStatus.demoReadonly;

  bool _isEnabled(String id) {
    if (isDemoProvider(id)) return false;
    return _enabledById[id] ?? _providerById[id]?.enabled ?? false;
  }

  List<SourceOriginBadgeInfo> _badgesFor(String providerId) {
    if (widget.origins.isNotEmpty) {
      final direct = aggregateOriginsForProvider(providerId, widget.origins);
      if (direct.isNotEmpty) return direct;
    }
    return SourceOriginRegistry.originsOf(providerId);
  }

  Future<void> _toggleSingle(SourceAvailabilityResult item, bool next) async {
    if (_isDemoItem(item) || _applyingBatch || _togglingIds.contains(item.id)) {
      return;
    }
    setState(() => _togglingIds.add(item.id));
    try {
      final ok = await SourinApi.setProviderEnabled(item.id, next);
      if (!mounted) return;
      if (!ok) {
        showAppToast(context, '源已不存在，请刷新列表', style: errToastStyle());
        return;
      }
      setState(() => _enabledById[item.id] = next);
      await widget.onMutated();
    } catch (e) {
      if (mounted) {
        showAppToast(
          context,
          userErrorText(e, fallback: '切换源状态失败'),
          style: errToastStyle(),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _togglingIds.remove(item.id));
      }
    }
  }

  Future<void> _disableUnavailable() async {
    if (_checking || _applyingBatch) return;
    final targets = _results
        .where(
          (item) =>
              item.status == SourceAvailabilityStatus.unavailable &&
              !_isDemoItem(item) &&
              !_isCatalogOnlyItem(item) &&
              _isEnabled(item.id),
        )
        .toList(growable: false);
    if (targets.isEmpty) {
      showAppToast(context, '当前没有需要停用的不可用源');
      return;
    }
    setState(() => _applyingBatch = true);
    var changed = 0;
    var failed = 0;
    try {
      for (final item in targets) {
        try {
          final ok = await SourinApi.setProviderEnabled(item.id, false);
          if (ok) {
            _enabledById[item.id] = false;
            changed++;
          } else {
            failed++;
          }
        } catch (_) {
          failed++;
        }
      }
      if (changed > 0) {
        await widget.onMutated();
      }
      if (!mounted) return;
      setState(() {});
      final summary = failed == 0
          ? '已停用 $changed 个不可用源'
          : '已停用 $changed 个不可用源，$failed 个失败';
      showAppToast(
        context,
        summary,
        style: failed == 0 ? okToastStyle() : null,
      );
    } finally {
      if (mounted) setState(() => _applyingBatch = false);
    }
  }

  Future<void> _enableOnlyAvailable() async {
    if (_checking || _applyingBatch) return;
    final toEnable = _results
        .where(
          (item) =>
              item.status == SourceAvailabilityStatus.available &&
              !_isDemoItem(item) &&
              !_isCatalogOnlyItem(item) &&
              !_isEnabled(item.id),
        )
        .toList(growable: false);
    final toDisable = _results
        .where(
          (item) =>
              item.status == SourceAvailabilityStatus.unavailable &&
              !_isDemoItem(item) &&
              !_isCatalogOnlyItem(item) &&
              _isEnabled(item.id),
        )
        .toList(growable: false);
    if (toEnable.isEmpty && toDisable.isEmpty) {
      showAppToast(context, '当前源状态已符合「仅启用可用源」');
      return;
    }
    setState(() => _applyingBatch = true);
    var enabledCount = 0;
    var disabledCount = 0;
    var failed = 0;
    try {
      for (final item in toEnable) {
        try {
          final ok = await SourinApi.setProviderEnabled(item.id, true);
          if (ok) {
            _enabledById[item.id] = true;
            enabledCount++;
          } else {
            failed++;
          }
        } catch (_) {
          failed++;
        }
      }
      for (final item in toDisable) {
        try {
          final ok = await SourinApi.setProviderEnabled(item.id, false);
          if (ok) {
            _enabledById[item.id] = false;
            disabledCount++;
          } else {
            failed++;
          }
        } catch (_) {
          failed++;
        }
      }
      if (enabledCount > 0 || disabledCount > 0) {
        await widget.onMutated();
      }
      if (!mounted) return;
      setState(() {});
      final parts = <String>[
        if (enabledCount > 0) '启用 $enabledCount 个可用源',
        if (disabledCount > 0) '停用 $disabledCount 个不可用源',
        if (failed > 0) '$failed 个操作失败',
      ];
      showAppToast(
        context,
        parts.isEmpty ? '没有源状态发生变更' : '已${parts.join('，')}',
        style: failed == 0 ? okToastStyle() : null,
      );
    } finally {
      if (mounted) setState(() => _applyingBatch = false);
    }
  }

  Future<void> _openDemoSource() async {
    if (widget.onViewDemoSource != null) {
      await widget.onViewDemoSource!();
      return;
    }
    await showDemoSourceViewerDialog(context);
  }

  List<SourceAvailabilityResult> get _filteredResults {
    return switch (_filter) {
      SourceAvailabilityFilter.all => _results,
      SourceAvailabilityFilter.available =>
        _results
            .where(
              (r) =>
                  r.status == SourceAvailabilityStatus.available &&
                  !_isDemoItem(r) &&
                  !_isCatalogOnlyItem(r),
            )
            .toList(growable: false),
      SourceAvailabilityFilter.unavailable =>
        _results
            .where(
              (r) =>
                  r.status == SourceAvailabilityStatus.unavailable &&
                  !_isDemoItem(r) &&
                  !_isCatalogOnlyItem(r),
            )
            .toList(growable: false),
      SourceAvailabilityFilter.loginRequired =>
        _results
            .where(
              (r) =>
                  r.status == SourceAvailabilityStatus.loginRequired &&
                  !_isDemoItem(r) &&
                  !_isCatalogOnlyItem(r),
            )
            .toList(growable: false),
    };
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final availableCount = _results
        .where(
          (r) =>
              r.status == SourceAvailabilityStatus.available &&
              !_isDemoItem(r) &&
              !_isCatalogOnlyItem(r),
        )
        .length;
    final unavailableCount = _results
        .where(
          (r) =>
              r.status == SourceAvailabilityStatus.unavailable &&
              !_isDemoItem(r) &&
              !_isCatalogOnlyItem(r),
        )
        .length;
    final loginCount = _results
        .where(
          (r) =>
              r.status == SourceAvailabilityStatus.loginRequired &&
              !_isDemoItem(r) &&
              !_isCatalogOnlyItem(r),
        )
        .length;
    final catalogCount = _results.where(_isCatalogOnlyItem).length;
    final demoCount = _results.where(_isDemoItem).length;
    final filtered = _filteredResults;
    final disableableUnavailableCount = _results
        .where(
          (item) =>
              item.status == SourceAvailabilityStatus.unavailable &&
              !_isDemoItem(item) &&
              !_isCatalogOnlyItem(item) &&
              _isEnabled(item.id),
        )
        .length;

    return AppDialogShell(
      key: const ValueKey('source-availability-dialog'),
      title: '源可用性检测',
      subtitle: '支持按状态筛选、单行即时开关与批量启停',
      width: 680,
      maxHeight: 680,
      scrollable: false,
      onClose: () => Navigator.of(context).pop(),
      closeEnabled: !_applyingBatch,
      actions: Wrap(
        spacing: Sp.x2,
        runSpacing: Sp.x2,
        alignment: WrapAlignment.end,
        children: [
          ui.OutlinedButton(
            key: const ValueKey('availability-disable-unavailable'),
            onPressed: _checking || _applyingBatch || _results.isEmpty
                ? null
                : _disableUnavailable,
            child: Text(
              disableableUnavailableCount > 0
                  ? '停用不可用源（$disableableUnavailableCount）'
                  : '停用不可用源',
            ),
          ),
          ui.FilledButton(
            key: const ValueKey('availability-enable-only-available'),
            onPressed: _checking || _applyingBatch || _results.isEmpty
                ? null
                : _enableOnlyAvailable,
            child: const Text('仅启用可用源'),
          ),
          ui.TextButton(
            onPressed: _applyingBatch ? null : () => Navigator.of(context).pop(),
            child: const Text('完成'),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_checking || _applyingBatch)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: Sp.x6),
              child: miuix.MiuixLinearProgressIndicator(),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(Sp.x6, Sp.x2, Sp.x6, Sp.x2),
            child: Wrap(
              key: const ValueKey('availability-summary-bar'),
              spacing: Sp.x2,
              runSpacing: Sp.x2,
              children: [
                _SummaryStatChip(
                  key: const ValueKey('availability-stat-available'),
                  label: '可用',
                  count: availableCount,
                  foreground: dark
                      ? const Color(0xFF6BE09B)
                      : const Color(0xFF15803D),
                  background: dark
                      ? const Color(0xFF143020)
                      : const Color(0xFFE6F6EC),
                ),
                _SummaryStatChip(
                  key: const ValueKey('availability-stat-unavailable'),
                  label: '不可用',
                  count: unavailableCount,
                  foreground: dark
                      ? const Color(0xFFFCA5A5)
                      : const Color(0xFFB91C1C),
                  background: dark
                      ? const Color(0xFF3A181B)
                      : const Color(0xFFFEE2E2),
                ),
                _SummaryStatChip(
                  key: const ValueKey('availability-stat-loginRequired'),
                  label: '需登录',
                  count: loginCount,
                  foreground: dark
                      ? const Color(0xFFFCD34D)
                      : const Color(0xFF92400E),
                  background: dark
                      ? const Color(0xFF332610)
                      : const Color(0xFFFEF3C7),
                ),
                _SummaryStatChip(
                  key: const ValueKey('availability-stat-catalogOnly'),
                  label: '仅信息源',
                  count: catalogCount,
                  foreground: dark
                      ? const Color(0xFF7DD3FC)
                      : const Color(0xFF0369A1),
                  background: dark
                      ? const Color(0xFF132A3A)
                      : const Color(0xFFE0F2FE),
                ),
                _SummaryStatChip(
                  key: const ValueKey('availability-stat-demoReadonly'),
                  label: '示例只读',
                  count: demoCount,
                  foreground: colors.onSurfaceVariant,
                  background: colors.surfaceContainerHighest,
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(Sp.x6, 0, Sp.x6, Sp.x2),
            child: Wrap(
              spacing: Sp.x2,
              runSpacing: Sp.x2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final filter in SourceAvailabilityFilter.values)
                  ui.ChoiceChip(
                    key: ValueKey('availability-filter-${filter.name}'),
                    label: Text(filter.label),
                    selected: _filter == filter,
                    onSelected: (_) => setState(() => _filter = filter),
                  ),
                ui.TextButton.icon(
                  key: const ValueKey('availability-recheck'),
                  onPressed: _checking || _applyingBatch ? null : _runCheck,
                  icon: const Icon(AppIcons.refresh, size: 16),
                  label: Text(_checking ? '检测中…' : '重新检测'),
                ),
              ],
            ),
          ),
          const ui.Divider(height: 1),
          Expanded(
            child: _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(Sp.x6),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _error!,
                            style: TextStyle(
                              color: colors.error,
                              fontSize: FontSizes.sm,
                              letterSpacing: 0,
                            ),
                          ),
                          const SizedBox(height: Sp.x3),
                          ui.OutlinedButton(
                            onPressed: _checking ? null : _runCheck,
                            child: const Text('重试检测'),
                          ),
                        ],
                      ),
                    ),
                  )
                : _checking && _results.isEmpty
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(Sp.x6),
                      child: Text(
                        '正在检测源可用性…',
                        style: TextStyle(letterSpacing: 0),
                      ),
                    ),
                  )
                : filtered.isEmpty
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(Sp.x6),
                      child: Text(
                        '当前筛选下没有源',
                        style: TextStyle(letterSpacing: 0),
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Sp.x6,
                      vertical: Sp.x2,
                    ),
                    itemCount: filtered.length,
                    separatorBuilder: (_, _) => const ui.Divider(height: 1),
                    itemBuilder: (context, index) => _buildRow(filtered[index]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildRow(SourceAvailabilityResult item) {
    final colors = Theme.of(context).colorScheme;
    final provider = _providerById[item.id];
    final rawName = provider?.name ?? item.name;
    final displayName = sourceDisplayLabel(
      rawName.isEmpty ? item.id : rawName,
      providerId: item.id,
    );
    final isDemo = _isDemoItem(item);
    final isCatalog = _isCatalogOnlyItem(item);
    final enabled = _isEnabled(item.id);
    final toggling = _togglingIds.contains(item.id);
    final badges = _badgesFor(item.id);

    final statusLabel = _statusLabelOf(
      item,
      isCatalog: isCatalog,
      isDemo: isDemo,
    );
    final statusStyle = _statusColorsOf(
      item.status,
      isCatalog: isCatalog,
      isDemo: isDemo,
      brightness: colors.brightness,
      colors: colors,
    );

    final detailParts = <String>[
      if (isCatalog) '推荐榜单 · 自动寻源',
      if (isDemo) '示例插件仅用于查看源码',
      if (item.reason != null && item.reason!.trim().isNotEmpty)
        item.reason!.trim(),
    ];

    return Padding(
      key: ValueKey('availability-row-${item.id}'),
      padding: const EdgeInsets.symmetric(vertical: Sp.x2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                  spacing: Sp.x2,
                  runSpacing: Sp.x1,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.base,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurface,
                        letterSpacing: 0,
                      ),
                    ),
                    if (badges.isNotEmpty)
                      SourceOriginBadge(
                        info: badges.first,
                        compact: true,
                        extraCount: badges.length - 1,
                      ),
                    _StatusChip(
                      label: statusLabel,
                      foreground: statusStyle.$1,
                      background: statusStyle.$2,
                    ),
                  ],
                ),
                if (detailParts.isNotEmpty) ...[
                  const SizedBox(height: Sp.x1),
                  Text(
                    detailParts.join(' · '),
                    maxLines: 2,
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
          const SizedBox(width: Sp.x2),
          if (isDemo)
            Wrap(
              spacing: Sp.x1,
              runSpacing: Sp.x1,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '仅查看',
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: colors.onSurfaceVariant,
                    letterSpacing: 0,
                  ),
                ),
                ui.Switch(
                  key: ValueKey('availability-switch-${item.id}'),
                  value: false,
                  onChanged: null,
                ),
                ui.TextButton(
                  key: ValueKey('availability-view-demo-${item.id}'),
                  onPressed: _openDemoSource,
                  child: const Text('查看源码'),
                ),
              ],
            )
          else
            Semantics(
              container: true,
              label: '启用 $displayName',
              child: ui.Switch(
                key: ValueKey('availability-switch-${item.id}'),
                value: enabled,
                onChanged: _applyingBatch || toggling
                    ? null
                    : (next) => unawaited(_toggleSingle(item, next)),
              ),
            ),
        ],
      ),
    );
  }

  String _statusLabelOf(
    SourceAvailabilityResult item, {
    required bool isCatalog,
    required bool isDemo,
  }) {
    if (isDemo) return '示例只读';
    if (isCatalog) return '仅信息源';
    return switch (item.status) {
      SourceAvailabilityStatus.available =>
        item.latencyMs != null ? '可用 ${item.latencyMs}ms' : '可用',
      SourceAvailabilityStatus.unavailable => '不可用',
      SourceAvailabilityStatus.loginRequired => '需登录',
      SourceAvailabilityStatus.catalogOnly => '仅信息源',
      SourceAvailabilityStatus.demoReadonly => '示例只读',
    };
  }

  (Color, Color) _statusColorsOf(
    SourceAvailabilityStatus status, {
    required bool isCatalog,
    required bool isDemo,
    required Brightness brightness,
    required ColorScheme colors,
  }) {
    final dark = brightness == Brightness.dark;
    if (isDemo) {
      return (colors.onSurfaceVariant, colors.surfaceContainerHighest);
    }
    if (isCatalog) {
      return dark
          ? (const Color(0xFF7DD3FC), const Color(0xFF132A3A))
          : (const Color(0xFF0369A1), const Color(0xFFE0F2FE));
    }
    return switch (status) {
      SourceAvailabilityStatus.available =>
        dark
            ? (const Color(0xFF6BE09B), const Color(0xFF143020))
            : (const Color(0xFF15803D), const Color(0xFFE6F6EC)),
      SourceAvailabilityStatus.unavailable =>
        dark
            ? (const Color(0xFFFCA5A5), const Color(0xFF3A181B))
            : (const Color(0xFFB91C1C), const Color(0xFFFEE2E2)),
      SourceAvailabilityStatus.loginRequired =>
        dark
            ? (const Color(0xFFFCD34D), const Color(0xFF332610))
            : (const Color(0xFF92400E), const Color(0xFFFEF3C7)),
      SourceAvailabilityStatus.catalogOnly =>
        dark
            ? (const Color(0xFF7DD3FC), const Color(0xFF132A3A))
            : (const Color(0xFF0369A1), const Color(0xFFE0F2FE)),
      SourceAvailabilityStatus.demoReadonly => (
        colors.onSurfaceVariant,
        colors.surfaceContainerHighest,
      ),
    };
  }
}

class _SummaryStatChip extends StatelessWidget {
  const _SummaryStatChip({
    super.key,
    required this.label,
    required this.count,
    required this.foreground,
    required this.background,
  });

  final String label;
  final int count;
  final Color foreground;
  final Color background;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(6),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: Sp.x2, vertical: Sp.x1),
      child: Text(
        '$label $count',
        style: TextStyle(
          fontSize: FontSizes.cap,
          fontWeight: FontWeight.w600,
          color: foreground,
          letterSpacing: 0,
        ),
      ),
    ),
  );
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({
    required this.label,
    required this.foreground,
    required this.background,
  });

  final String label;
  final Color foreground;
  final Color background;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(6),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: FontSizes.cap,
          fontWeight: FontWeight.w600,
          color: foreground,
          letterSpacing: 0,
        ),
      ),
    ),
  );
}

class _DemoSourceViewerDialog extends StatefulWidget {
  const _DemoSourceViewerDialog({
    required this.file,
    required this.title,
  });

  final String file;
  final String title;

  @override
  State<_DemoSourceViewerDialog> createState() =>
      _DemoSourceViewerDialogState();
}

class _DemoSourceViewerDialogState extends State<_DemoSourceViewerDialog> {
  String _source = '';
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final text = await SourinApi.readPlugin(widget.file);
      if (!mounted) return;
      setState(() {
        _source = text;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = userErrorText(e, fallback: '读取示例源码失败');
        _loading = false;
      });
    }
  }

  Future<void> _copy() async {
    if (_source.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: _source));
    if (mounted) {
      showAppToast(context, '已复制示例源码', style: okToastStyle());
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AppDialogShell(
      key: const ValueKey('demo-source-viewer-dialog'),
      title: widget.title,
      subtitle: '示例插件仅用于开发参考，不可启用或保存修改（${widget.file}）',
      width: 680,
      maxHeight: 620,
      onClose: () => Navigator.of(context).pop(),
      actions: Wrap(
        spacing: Sp.x2,
        runSpacing: Sp.x2,
        children: [
          ui.OutlinedButton.icon(
            key: const ValueKey('demo-source-copy'),
            onPressed: _loading || _source.isEmpty ? null : _copy,
            icon: const Icon(AppIcons.copy_all, size: 16),
            label: const Text('复制源码'),
          ),
          ui.FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
      child: _loading
          ? const Padding(
              padding: EdgeInsets.symmetric(vertical: Sp.x6),
              child: Center(child: miuix.MiuixLinearProgressIndicator()),
            )
          : _error != null
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _error!,
                  style: TextStyle(color: colors.error, letterSpacing: 0),
                ),
                const SizedBox(height: Sp.x2),
                ui.TextButton(
                  onPressed: _load,
                  child: const Text('重试'),
                ),
              ],
            )
          : DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(Radii.xs),
                border: Border.all(color: colors.outlineVariant),
              ),
              child: Padding(
                padding: const EdgeInsets.all(Sp.x3),
                child: SelectableText(
                  _source.isEmpty ? '// 示例源码为空' : _source,
                  key: const ValueKey('demo-source-viewer-code'),
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: FontSizes.cap,
                    height: 1.45,
                    color: colors.onSurface,
                    letterSpacing: 0,
                  ),
                ),
              ),
            ),
    );
  }
}

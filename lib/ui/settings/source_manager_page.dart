import 'dart:async';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';

import '../../core/ffi.dart' show SourinCoreException, userErrorText;
import '../../core/home_failure_retry.dart';
import '../../core/provider_display.dart';
import '../../core/source_discovery.dart';
import '../../core/source_health.dart';
import '../../core/source_origin_display.dart';
import '../../core/sourin_api.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import '../widgets/app_dialog_shell.dart';
import '../widgets/app_menu.dart';
import '../widgets/app_toast.dart';
import '../widgets/miuix_controls.dart' as ui;
import '../widgets/overlay_motion.dart';
import '../widgets/plugin_speedtest.dart';
import '../widgets/plugin_edit_dialog.dart';
import '../widgets/source_availability_dialog.dart';
import '../widgets/settings_dropdown.dart';
import '../widgets/settings_sub_page.dart';
import '../widgets/reorderable_card_grid.dart' show ReorderableCardGrid;
import '../widgets/source_bar.dart' show sourceDisplayLabel;
import '../widgets/source_address_fields.dart';
import '../widgets/source_origin_badge.dart';
import '../widgets/source_pan_badge.dart';
import '../widgets/override_editor_dialog.dart';
import '../widgets/tvbox_source_panel.dart';
import 'pan_settings_page.dart';
import 'source_discovery_page.dart';
import '../widgets/push_link_dialog.dart';

/// 识别应用自研接管的个人网盘目录源（需在账号中心登录对应网盘后浏览与搜索）
bool isBuiltinPersonalDriveProvider(String providerId) =>
    providerId.startsWith('csp-pan-') || providerId == 'csp-my-drive';

enum ManagedSourceType {
  all('全部'),
  js('JS'),
  tvbox('聚合来源'),
  live('直播');

  const ManagedSourceType(this.label);
  final String label;
}

enum ManagedSourceStatus {
  all('全部'),
  enabled('已启用'),
  disabled('已停用');

  const ManagedSourceStatus(this.label);
  final String label;
}

enum ManagedSourceViewMode {
  flat('平铺列表'),
  grouped('按聚合分组');

  const ManagedSourceViewMode(this.label);
  final String label;
}

/// The provider id remains the routing and persistence identity. A display name
/// never merges providers; only catalog groups may identify shared upstreams.
List<ProviderManifest> managedSourceList(
  List<ProviderManifest> providers, {
  ManagedSourceType type = ManagedSourceType.all,
  ManagedSourceStatus status = ManagedSourceStatus.all,
  String query = '',
  SourceOrigin? origin,
}) {
  final needle = query.trim().toLowerCase();
  return providers
      .where((p) {
        if (p.id == 'tvbox_agg' || p.kind == 'declarative' || p.hidden)
          return false;
        if (status == ManagedSourceStatus.enabled && !p.enabled) return false;
        if (status == ManagedSourceStatus.disabled && p.enabled) return false;
        if (origin != null &&
            !origin.providerIds.contains(p.id) &&
            !origin.relatedProviderIds.contains(p.id)) {
          return false;
        }
        if (needle.isNotEmpty &&
            !'${p.name} ${chineseSourceNameFor(p.name, providerId: p.id)} ${p.id} ${ProviderRemarks.of(p.id)}'
                .toLowerCase()
                .contains(needle))
          return false;
        return switch (type) {
          ManagedSourceType.all => true,
          ManagedSourceType.js => p.kind == 'js',
          ManagedSourceType.tvbox => p.kind == 'tvbox',
          ManagedSourceType.live => p.capabilities.live,
        };
      })
      .toList(growable: false);
}

bool _hasRemoteSourceAddress(SourceOrigin origin) {
  final uri = Uri.tryParse(origin.primaryUrl.trim());
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

/// Catalog origins also own individual JS/live address settings. Only TVBox
/// subscriptions belong in the aggregate-origin filter, even with 0/1 children.
bool isTvboxSubscriptionOrigin(SourceOrigin origin) =>
    origin.kind == 'tvbox' && _hasRemoteSourceAddress(origin);

String sourceOriginDescription(
  SourceOrigin? origin,
  ProviderManifest provider, {
  List<SourceOrigin> origins = const [],
  bool installedFromDiscovery = false,
}) {
  final aggregateOrigins = aggregateOriginsForProvider(provider.id, origins);
  if (aggregateOrigins.isNotEmpty) {
    final label = formatProviderOriginsLabel(aggregateOrigins);
    if (label.isNotEmpty) return label;
  }
  if (origin != null && isTvboxSubscriptionOrigin(origin)) {
    return '来自 ${formatOriginShortName(origin)}';
  }
  final remote = origin != null && _hasRemoteSourceAddress(origin);
  return switch (provider.kind) {
    'js' => remote ? 'JS 源' : '本地 JS',
    'http' => 'HTTP 源',
    'tvbox' => installedFromDiscovery ? 'TVBox 源' : '本地 TVBox',
    'm3u_live' => remote ? '直播订阅' : '本地直播',
    _ => provider.capabilities.live ? (remote ? '直播订阅' : '本地直播') : '内置源',
  };
}

DiscoveredSource? _installedDiscoverySource(
  DiscoverySnapshot? snapshot,
  String providerId,
) => snapshot?.candidates
    .where(
      (candidate) => candidate.installed && candidate.providerId == providerId,
    )
    .firstOrNull;

String _githubOriginDescription(DiscoveredSource source) {
  final repository = source.repository.trim();
  return repository.isEmpty ? '来自 GitHub' : '来自 GitHub · $repository';
}

Widget _managedSourceTitle(ProviderManifest provider, {TextStyle? style}) {
  final name = sourceDisplayLabel(provider.name, providerId: provider.id);
  final title = ui.Tooltip(
    message: name,
    child: Text(name, maxLines: 2, overflow: TextOverflow.ellipsis, style: style),
  );
  if (provider.kind != 'tvbox') return title;
  return ValueListenableBuilder<DiscoverySnapshot?>(
    valueListenable: SourceDiscoveryService.current,
    child: title,
    builder: (context, snapshot, child) {
      final label = sourcePanLabel(
        providerId: provider.id, api: snapshot?.installedApiFor(provider.id),
      );
      if (label == null) return child!;
      return Row(
        children: [
          SourcePanBadge(label: label),
          const SizedBox(width: Sp.x1),
          Expanded(child: child!),
        ],
      );
    },
  );
}

/// 仅格式化真实 TVBox 父订阅 clock，不借用播放列表或成功端点的状态。
String? _sourceOriginLastUpdateText(SourceOrigin? origin) {
  if (origin == null || !isTvboxSubscriptionOrigin(origin)) {
    return null;
  }
  if (origin.lastUpdateAt > 0 && origin.lastUpdateSummary?.needsAttention == true) {
    return '所属订阅已读取 ${tvboxShortTime(origin.lastUpdateAt)} · 有待处理项';
  }
  return tvboxLastUpdateText(
    TvboxSourceInfo(
      id: origin.id,
      name: origin.name,
      api: '',
      sourceUrl: origin.primaryUrl,
      needsSource: false,
      lastUpdateAt: origin.lastUpdateAt,
      lastUpdateOk: origin.lastUpdateOk,
    ),
  );
}

String _sourceOriginFailureText(SourceOrigin origin) {
  // 原始原因只用于判断有没有原因；不进入异常、日志、Tooltip 或可见文案。
  // 仅在整个订阅未读取（无分类统计）时调用；分类统计由调用处单独显示。
  final hasReason = (origin.lastUpdateError ?? '').trim().isNotEmpty;
  final safeReason = hasReason
      ? '订阅地址读取失败，请检查地址、网络或代理后重试'
      : '后端没有给出原因';
  return userErrorText(
    SourinCoreException(safeReason, 'other'),
    fallback: '订阅更新失败，请稍后重试',
  );
}

class SourceManagerPage extends StatefulWidget {
  const SourceManagerPage({
    super.key,
    required this.onSourcesChanged,
    required this.onImportTvbox,
    required this.onPasteJs,
    required this.onEditProvider,
    required this.onConfigureProvider,
    required this.onRemoveProvider,
    this.onHealthCheck,
    this.onRetryHomeFailures,
    this.onReload,
    this.onSortBySpeed,
    this.onPanShare,
    this.onSpeedTestFinished,
    this.activity,
    this.initialType = ManagedSourceType.all,
    this.subscriptionSettings,
  });

  final ManagedSourceType initialType;
  final VoidCallback onSourcesChanged;
  // Delegated actions own their save/cancel/error outcome and notify the shell
  // after persistence. Returning from a dialog is not a source mutation.
  final Future<void> Function() onImportTvbox;
  final Future<void> Function() onPasteJs;
  final Future<void> Function(ProviderManifest) onEditProvider;
  final Future<void> Function(ProviderManifest) onConfigureProvider;
  final Future<void> Function(ProviderManifest) onRemoveProvider;
  final Future<void> Function()? onHealthCheck;
  final HomeFailureRetry? onRetryHomeFailures;
  final Future<void> Function()? onReload;
  final Future<void> Function()? onSortBySpeed;
  final Future<void> Function()? onPanShare;
  final void Function(int ok, int total)? onSpeedTestFinished;
  final Widget? activity;
  final Widget? subscriptionSettings;

  @override
  State<SourceManagerPage> createState() => _SourceManagerPageState();
}

class _SourceManagerPageState extends State<SourceManagerPage> {
  static const _inlineSubscriptionLimit = 3;

  List<ProviderManifest> _providers = const [];
  SourceCatalog? _catalog;
  Map<String, SourceOrigin> _originsByProvider = const {};
  Map<String, SourceOriginGroup> _groupsByProvider = const {};
  ManagedSourceType _type = ManagedSourceType.all;
  ManagedSourceStatus _status = ManagedSourceStatus.all;
  ManagedSourceViewMode _viewMode = ManagedSourceViewMode.flat;
  String _query = '';
  final _searchController = TextEditingController();
  String? _originId;
  bool _subscriptionsExpanded = false;
  final Set<String> _collapsedGroupKeys = <String>{};
  bool _loading = true;
  bool _busy = false;
  String? _error;
  int _loadEpoch = 0;
  String? _retryingHomeSource;
  final Map<String, HomeFailureRetryResult> _homeRetryResults = {};
  final Map<String, SourceConfigurationToken?> _homeRetryConfigurations = {};

  Future<void> _retryHomeFailures(ProviderManifest provider) async {
    final action = widget.onRetryHomeFailures;
    if (action == null || _busy || _retryingHomeSource != null) return;
    final epoch = _loadEpoch;
    final health = SourceHealthStore.instance;
    final configuration = health.captureConfiguration(provider.id);
    setState(() {
      _retryingHomeSource = provider.id;
      _homeRetryResults.remove(provider.id);
      _homeRetryConfigurations.remove(provider.id);
    });
    var result = const HomeFailureRetryResult(HomeFailureRetryStatus.failed);
    try {
      result = await action(provider.id);
    } catch (_) {
      // Never expose raw source URLs, credentials or transport errors here.
    } finally {
      if (mounted) {
        setState(() {
          _retryingHomeSource = null;
          if (epoch == _loadEpoch) {
            _homeRetryConfigurations[provider.id] =
                health.captureConfiguration(provider.id);
            _homeRetryResults[provider.id] =
                result.status == HomeFailureRetryStatus.completed &&
                    (configuration == null ||
                        !health.isConfigurationCurrent(configuration))
                ? HomeFailureRetryResult(HomeFailureRetryStatus.stale,
                    attempted: result.attempted,
                    succeeded: result.succeeded,
                    failed: result.failed)
                : result;
          }
        });
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _type = widget.initialType;
    unawaited(_load());
    unawaited(SourceHealthStore.instance.load());
    // Read persisted provenance; opening source management must not start a scan.
    unawaited(
      SourceDiscoveryService.refresh().then<void>(
        (_) {},
        onError: (Object _) {},
      ),
    );
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final epoch = ++_loadEpoch;
    try {
      final results = await Future.wait<Object>([
        SourinApi.listProviders(),
        SourinApi.sourceCatalogGet(),
      ]);
      if (!mounted || epoch != _loadEpoch) return;
      final providers = results[0] as List<ProviderManifest>;
      final catalog = results[1] as SourceCatalog;
      SourceOriginRegistry.syncCatalog(catalog);
      setState(() {
        _providers = providers;
        _catalog = catalog;
        final origins = <String, SourceOrigin>{};
        final groups = <String, SourceOriginGroup>{};
        for (final origin in _catalog!.origins) {
          for (final id in origin.providerIds) {
            origins.putIfAbsent(id, () => origin);
          }
        }
        for (final origin in _catalog!.origins) {
          for (final id in origin.relatedProviderIds) {
            origins.putIfAbsent(id, () => origin);
          }
        }
        for (final group in _catalog!.groups) {
          if (group.providerIds.length < 2) continue;
          for (final id in group.providerIds) {
            groups.putIfAbsent(id, () => group);
          }
        }
        _originsByProvider = origins;
        _groupsByProvider = groups;
        if (!_catalog!.origins.any(
          (o) => o.id == _originId && isTvboxSubscriptionOrigin(o),
        )) {
          _originId = null;
        }
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (mounted && epoch == _loadEpoch) {
        setState(() {
          _error = userErrorText(e);
          _loading = false;
        });
      }
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      if (mounted) await _load();
    } catch (e) {
      if (mounted) setState(() => _error = userErrorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _retryLoad() async {
    if (!mounted || _loading || _busy) return;
    setState(() => _loading = true);
    await _load();
  }

  Future<void> _change(Future<void> Function() persist) => _run(() async {
    await persist();
    // Home/search must reject old work before the catalog reload can finish.
    widget.onSourcesChanged();
  });

  SourceOrigin? _originOf(String providerId) => _originsByProvider[providerId];

  SourceOriginGroup? _groupOf(String providerId) =>
      _groupsByProvider[providerId];

  SourceOrigin? get _selectedOrigin => _catalog?.origins
      .where((o) => o.id == _originId && isTvboxSubscriptionOrigin(o))
      .firstOrNull;

  Future<void> _updateOrigin(SourceOrigin origin) async {
    if (_busy) return;
    final changed = await TvboxUpdateDialog.show(
      context,
      id: origin.id,
      name: formatOriginShortName(origin),
      sourceUrl: origin.primaryUrl,
      readOnlySourceUrl: true,
    );
    if (!mounted) {
      return;
    }
    if (changed) {
      widget.onSourcesChanged();
    }
    // 成功无变更和失败尝试也能更新 clock，关闭后读取持久化结果。
    await _load();
  }

  Future<void> _openAvailabilityCheck() async {
    if (_busy) return;
    final visible = managedSourceList(
      _providers,
      type: _type,
      status: _status,
      query: _query,
      origin: _selectedOrigin,
    );
    final targets = visible.isNotEmpty
        ? visible
        : managedSourceList(_providers);
    if (targets.isEmpty) {
      showAppToast(context, '当前没有可检测的源');
      return;
    }
    await showSourceAvailabilityDialog(
      context,
      providers: targets,
      origins: _catalog?.origins ?? const [],
      onMutated: () async {
        widget.onSourcesChanged();
        await _load();
      },
      onViewDemoSource: () => _openDemoSourceViewer(),
    );
  }

  Future<void> _openDemoSourceViewer([ProviderManifest? provider]) =>
      showDemoSourceViewerDialog(
        context,
        file: 'demo.js',
        title: provider == null
            ? '示例源源码（仅查看）'
            : '${sourceDisplayLabel(provider.name, providerId: provider.id)} · 源码（仅查看）',
      );

  bool _isUnavailableOrReadonlyForEnable(ProviderManifest provider) {
    if (isDemoProvider(provider.id)) return true;
    if (!provider.working) return true;
    final avail = SourceAvailabilityStore.of(provider.id);
    if (avail != null &&
        (avail.status == SourceAvailabilityStatus.unavailable ||
            avail.status == SourceAvailabilityStatus.demoReadonly)) {
      return true;
    }
    return false;
  }

  Future<void> _batchSetGroupEnabled(
    _ManagedSourceGroup group,
    bool enable,
  ) async {
    if (_busy) return;
    final candidates = <ProviderManifest>[];
    var skipped = 0;
    for (final provider in group.providers) {
      if (isDemoProvider(provider.id)) {
        skipped++;
        continue;
      }
      if (enable) {
        if (_isUnavailableOrReadonlyForEnable(provider)) {
          skipped++;
          continue;
        }
        if (!provider.enabled) candidates.add(provider);
      } else {
        if (provider.enabled) candidates.add(provider);
      }
    }
    if (candidates.isEmpty) {
      showAppToast(
        context,
        enable
            ? (skipped > 0
                ? '该分组没有可启用的源（已跳过 $skipped 个不可用或只读源）'
                : '该分组源均已启用')
            : '该分组没有已启用的源',
      );
      return;
    }
    var changed = 0;
    var failed = 0;
    await _run(() async {
      for (final provider in candidates) {
        try {
          final ok = await SourinApi.setProviderEnabled(provider.id, enable);
          if (ok) {
            changed++;
          } else {
            failed++;
          }
        } catch (_) {
          failed++;
        }
      }
      if (changed > 0) {
        widget.onSourcesChanged();
      }
    });
    if (!mounted) return;
    final verb = enable ? '启用' : '停用';
    final parts = <String>[
      '已$verb $changed 个源',
      if (enable && skipped > 0) '跳过 $skipped 个不可用或只读源',
      if (failed > 0) '$failed 个失败',
    ];
    showAppToast(
      context,
      parts.join('，'),
      style: failed == 0 && changed > 0 ? okToastStyle() : null,
    );
  }

  List<_ManagedSourceGroup> _buildSourceGroups(List<ProviderManifest> visible) {
    final subscriptions = (_catalog?.origins ?? const <SourceOrigin>[])
        .where(isTvboxSubscriptionOrigin)
        .toList(growable: false);
    final assignedIds = <String>{};
    final groups = <_ManagedSourceGroup>[];
    for (final origin in subscriptions) {
      final memberSet = <String>{
        ...origin.providerIds,
        ...origin.relatedProviderIds,
      };
      final members = visible
          .where((p) => memberSet.contains(p.id))
          .toList(growable: false);
      if (members.isEmpty) continue;
      for (final p in members) {
        assignedIds.add(p.id);
      }
      final host = Uri.tryParse(origin.primaryUrl.trim())?.host ?? '';
      groups.add(
        _ManagedSourceGroup(
          groupKey: 'origin:${origin.id}',
          title: formatOriginShortName(origin),
          hostLabel: host,
          origin: origin,
          badgeInfo: badgeInfoForOrigin(origin),
          providers: members,
        ),
      );
    }
    final standalone = visible
        .where((p) => !assignedIds.contains(p.id))
        .toList(growable: false);
    if (standalone.isNotEmpty) {
      groups.add(
        _ManagedSourceGroup(
          groupKey: 'standalone',
          title: '独立 / 内置源',
          hostLabel: '',
          origin: null,
          badgeInfo: null,
          providers: standalone,
        ),
      );
    }
    return groups;
  }

  Future<void> _editOrigin(SourceOrigin origin) async {
    final changed = await showAppDialog<bool>(
      context: context,
      builder: (_) => SourceAddressDialog(
        origin: origin,
        onSave: (name, primary, backups) async {
          await SourinApi.sourceCatalogSetOrigin(
            origin.id,
            name: name,
            primaryUrl: primary,
            backupUrls: backups,
          );
          widget.onSourcesChanged();
        },
      ),
    );
    if (changed == true && mounted) await _load();
  }

  Future<void> _installJs() async {
    final result = await showPluginEditDialog(context: context);
    if (result == null || !mounted) return;
    await _run(() async {
      await SourinApi.savePluginEditor(
        useLink: result.kind == PluginInputKind.link,
        link: result.link, source: result.source,
      );
      widget.onSourcesChanged();
    });
  }

  Future<void> _importLive() async {
    final changed = await showAppDialog<bool>(
      context: context,
      builder: (_) => SourceAddressDialog(
        origin: const SourceOrigin(id: '', kind: 'live'),
        title: '添加直播',
        onSave: (name, primary, backups) async {
          await SourinApi.importLiveSource(
            primary,
            name: name,
            backupUrls: backups,
          );
          widget.onSourcesChanged();
        },
      ),
    );
    if (changed == true && mounted) await _load();
  }

  Future<void> _importLocalDirectory() => _run(() async {
    final path = await getDirectoryPath(confirmButtonText: '添加此目录');
    if (path == null || !mounted) return;
    final result = await SourinApi.importLocalDirectory(path);
    if (result.imported.isEmpty) {
      throw SourinCoreException('无法添加本机目录，请确认目录可读后重试', 'other');
    }
    if (!mounted) return;
    if (_originId != null || _type != ManagedSourceType.all ||
        _status != ManagedSourceStatus.all || _query.isNotEmpty) {
      setState(() {
        _originId = null;
        _type = ManagedSourceType.all;
        _status = ManagedSourceStatus.all;
        _query = '';
        _searchController.clear();
      });
    }
    widget.onSourcesChanged();
  });

  Future<void> _selectProviders(SourceOriginGroup group) async {
    if (_busy) return;
    final changed = await showAppDialog<bool>(
      context: context,
      builder: (_) => SourceProvidersDialog(
        group: group,
        providers: _providers,
        origins: _catalog!.origins,
        onSave: (selected) async {
          await SourinApi.sourceCatalogSelectProviders(group.id, selected);
          widget.onSourcesChanged();
        },
      ),
    );
    if (changed == true && mounted) await _load();
  }

  Future<void> _openOrder() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SourceOrderPage(
          providers: managedSourceList(_providers),
          origins: _catalog?.origins ?? const [],
          onSaved: widget.onSourcesChanged,
          onSortBySpeed: widget.onSortBySpeed,
        ),
      ),
    );
    if (mounted) await _load();
  }

  Widget _originUpdateStatus(SourceOrigin origin) {
    final text = _sourceOriginLastUpdateText(origin);
    if (text == null) {
      return const SizedBox.shrink();
    }
    final colors = Theme.of(context).colorScheme;
    final failed = origin.lastUpdateAt > 0 && !origin.lastUpdateOk;
    final summary = origin.lastUpdateAt > 0 ? origin.lastUpdateSummary : null;
    final attention = summary?.needsAttention == true;
    return Column(
      key: const ValueKey('source-origin-update-status'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          text,
          key: const ValueKey('source-origin-last-update'),
          style: TextStyle(
            fontSize: FontSizes.cap,
            color: failed && !attention ? colors.error : colors.onSurfaceVariant,
          ),
        ),
        if (attention)
          Text(
            [
              if (summary!.failed > 0) '${summary.failed} 个源请求或配置失败',
              if (summary.unsupported > 0) '${summary.unsupported} 项尚未兼容',
              if (summary.pending > 0) '${summary.pending} 项未添加',
              '此状态属于整个订阅，不代表当前子源不可用',
            ].join('；'),
            key: const ValueKey('source-origin-update-summary'),
            style: TextStyle(fontSize: FontSizes.cap, color: colors.onSurfaceVariant),
          )
        else if (failed)
          Text(
            '失败原因：${_sourceOriginFailureText(origin)}',
            key: const ValueKey('source-origin-update-error'),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: FontSizes.cap, color: colors.error),
          ),
      ],
    );
  }

  Widget _originInlineStatus(SourceOrigin origin, {required String keySuffix}) {
    final text = _sourceOriginLastUpdateText(origin);
    if (text == null) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    final failed = origin.lastUpdateAt > 0 && !origin.lastUpdateOk;
    final summary = origin.lastUpdateAt > 0 ? origin.lastUpdateSummary : null;
    final attention = summary?.needsAttention == true;
    final detail = attention
        ? [
            if (summary!.failed > 0) '${summary.failed} 个源请求或配置失败',
            if (summary.unsupported > 0) '${summary.unsupported} 项尚未兼容',
            if (summary.pending > 0) '${summary.pending} 项未添加',
          ].join(' · ')
        : failed
        ? '失败原因：${_sourceOriginFailureText(origin)}'
        : null;
    return Padding(
      key: ValueKey('subscription-status-$keySuffix'),
      padding: const EdgeInsets.only(top: 2),
      child: Text(
        detail == null || detail.isEmpty ? text : '$text · $detail',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: FontSizes.cap,
          color: failed && !attention ? colors.error : colors.onSurfaceVariant,
          letterSpacing: 0,
        ),
      ),
    );
  }

  Widget _subscriptionRow(SourceOrigin origin) {
    final colors = Theme.of(context).colorScheme;
    final childCount = ({
      ...origin.providerIds,
      ...origin.relatedProviderIds,
    }).length;
    return Padding(
      key: ValueKey('subscription-overview-${origin.id}'),
      padding: const EdgeInsets.only(bottom: Sp.x2),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surfaceContainerHighest.withValues(alpha: 0.36),
          borderRadius: BorderRadius.circular(Radii.xs),
          border: Border.all(
            color: colors.outlineVariant.withValues(alpha: 0.72),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Sp.x3,
            vertical: Sp.x2,
          ),
          child: Row(
            children: [
              Icon(
                AppIcons.hub_outlined,
                size: 16,
                color: colors.primary,
              ),
              const SizedBox(width: Sp.x2),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Wrap(
                      spacing: Sp.x2,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        ui.TextButton(
                          onPressed: () => setState(() => _originId = origin.id),
                          child: Text(
                            '${formatOriginShortName(origin)} · $childCount 个子源',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0,
                            ),
                          ),
                        ),
                      ],
                    ),
                    _originInlineStatus(origin, keySuffix: origin.id),
                  ],
                ),
              ),
              const SizedBox(width: Sp.x2),
              Wrap(
                spacing: Sp.x1,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  ui.TextButton(
                    key: ValueKey('subscription-update-${origin.id}'),
                    onPressed: _busy ? null : () => _updateOrigin(origin),
                    child: const Text('订阅更新'),
                  ),
                  ui.TextButton(
                    key: ValueKey('subscription-edit-${origin.id}'),
                    onPressed: _busy ? null : () => _editOrigin(origin),
                    child: const Text('编辑地址'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSearchField(ColorScheme colors) => DecoratedBox(
    decoration: BoxDecoration(
      color: colors.surfaceContainerHighest.withValues(alpha: 0.42),
      borderRadius: BorderRadius.circular(Radii.xs),
      border: Border.all(
        color: colors.outlineVariant.withValues(alpha: 0.78),
      ),
    ),
    child: SizedBox(
      height: 38,
      child: Row(
        children: [
          Expanded(
            child: ui.TextField(
              key: const ValueKey('source-manager-search'),
              controller: _searchController,
              semanticLabel: '搜索源名称',
              onChanged: (value) => setState(() => _query = value),
              decoration: const InputDecoration(
                hintText: '搜索源名称、ID 或备注',
                border: InputBorder.none,
                isDense: true,
                contentPadding: EdgeInsets.symmetric(vertical: 8),
                prefixIcon: Icon(Icons.search, size: 18),
              ),
            ),
          ),
          if (_query.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: SizedBox(
                width: 28,
                height: 28,
                child: ui.IconButton(
                  key: const ValueKey('source-manager-search-clear'),
                  tooltip: '清空搜索',
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    AppIcons.close,
                    size: 16,
                    color: colors.onSurfaceVariant,
                  ),
                  onPressed: () {
                    _searchController.clear();
                    setState(() => _query = '');
                  },
                ),
              ),
            ),
        ],
      ),
    ),
  );

  Widget _buildPrimaryImportBar() => Wrap(
    spacing: Sp.x2,
    runSpacing: Sp.x1,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      ui.FilledButton.icon(
        onPressed: _busy ? null : () => _run(widget.onImportTvbox),
        icon: const Icon(Icons.add, size: 18),
        label: const Text('导入 TVBox'),
      ),
      ui.OutlinedButton(
        onPressed: _busy ? null : _installJs,
        child: const Text('安装 JS'),
      ),
      ui.OutlinedButton(
        onPressed: _busy ? null : _importLive,
        child: const Text('添加直播'),
      ),
    ],
  );

  Widget _buildToolbarMoreMenu() => AppMenuButton<String>(
    tooltip: '更多操作',
    icon: AppIcons.more_horiz,
    iconSize: 16,
    compact: true,
    buttonSize: 32,
    outlined: true,
    onSelected: (value) {
      if (value == 'local-directory') unawaited(_importLocalDirectory());
      if (value == 'paste') unawaited(_run(widget.onPasteJs));
      if (value == 'health' && widget.onHealthCheck != null) {
        unawaited(_run(widget.onHealthCheck!));
      }
      if (value == 'reload' && widget.onReload != null) {
        unawaited(_run(widget.onReload!));
      }
      if (value == 'pan') widget.onPanShare?.call();
      if (value == 'push-link') unawaited(showPushLinkDialog(context));
      if (value == 'auto-update' && widget.subscriptionSettings != null) {
        Navigator.of(context).push<void>(
          MaterialPageRoute<void>(
            builder: (_) => SettingsSubPage(
              title: '订阅自动更新',
              subtitle: '定时检查 TVBox 订阅并应用更新',
              children: [widget.subscriptionSettings!],
            ),
          ),
        );
      }
      if (value == 'discover') {
        Navigator.of(context).push<void>(
          MaterialPageRoute<void>(
            builder: (_) => SourceDiscoveryPage(
              onSourcesChanged: () {
                widget.onSourcesChanged();
                unawaited(_load());
              },
            ),
          ),
        );
      }
    },
    items: [
      if (widget.onHealthCheck != null)
        AppMenuItem(
          value: 'health',
          label: '健康检测',
          icon: AppIcons.monitor_heart_outlined,
          enabled: !_busy,
        ),
      if (widget.onReload != null)
        AppMenuItem(
          value: 'reload',
          label: '重新加载 JS',
          icon: AppIcons.refresh,
          enabled: !_busy,
        ),
      if (widget.subscriptionSettings != null)
        const AppMenuItem(
          value: 'auto-update',
          label: '订阅自动更新',
          icon: AppIcons.schedule,
        ),
      if (widget.onPanShare != null)
        const AppMenuItem(
          value: 'pan',
          label: '识别网盘链接',
          icon: AppIcons.cloud_outlined,
        ),
      const AppMenuItem(
        value: 'push-link',
        label: '打开推送链接',
        icon: AppIcons.link,
      ),
      if (defaultTargetPlatform == TargetPlatform.windows)
        AppMenuItem(
          value: 'local-directory',
          label: '添加本机目录',
          icon: AppIcons.folder_open_outlined,
          enabled: !_busy,
        ),
      const AppMenuItem(
        value: 'paste',
        label: '粘贴 JS 源码',
        icon: AppIcons.code,
      ),
      const AppMenuItem(
        value: 'discover',
        label: 'GitHub 源发现',
        icon: AppIcons.explore_outlined,
      ),
    ],
  );

  List<Widget> _filterControlItems(ColorScheme colors, {required bool showDivider}) => [
    for (final type in ManagedSourceType.values)
      ui.ChoiceChip(
        key: ValueKey('source-type-${type.name}'),
        label: Text(type.label),
        selected: _type == type,
        onSelected: (_) => setState(() => _type = type),
      ),
    if (showDivider)
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: ColoredBox(
          color: colors.outlineVariant.withValues(alpha: 0.75),
          child: const SizedBox(width: 1, height: 18),
        ),
      ),
    SearchableSourceOriginPicker(
      origins: _catalog?.origins ?? const [],
      selected: _originId,
      onSelected: (id) => setState(() => _originId = id),
    ),
    SizedBox(
      width: 148,
      child: Row(
        children: [
          Text(
            '状态：',
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
            ),
          ),
          Expanded(
            child: SettingsDropdown<ManagedSourceStatus>(
              key: const ValueKey('source-status-filter'),
              value: _status,
              options: [
                for (final status in ManagedSourceStatus.values)
                  SettingsDropdownOption(status, status.label),
              ],
              onChanged: (status) => setState(() => _status = status),
            ),
          ),
        ],
      ),
    ),
  ];

  List<Widget> _maintenanceControlItems() => [
    _SourceViewModeSwitch(
      value: _viewMode,
      onChanged: (mode) => setState(() => _viewMode = mode),
    ),
    ui.OutlinedButton(
      key: const ValueKey('source-availability-check'),
      onPressed: _busy ? null : _openAvailabilityCheck,
      child: const Text('检测可用性'),
    ),
    PluginSpeedTestAllButton(
      pluginIds: managedSourceList(_providers)
          .where(
            (p) =>
                p.enabled &&
                p.capabilities.vod &&
                !isCatalogOnlyProvider(p) &&
                !isDemoProvider(p.id),
          )
          .map((p) => p.id)
          .toList(),
      onFinished: widget.onSpeedTestFinished,
    ),
    ui.OutlinedButton(
      onPressed: _busy ? null : _openOrder,
      child: const Text('调整顺序'),
    ),
    _buildToolbarMoreMenu(),
  ];

  Widget _filters() {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final wideTop = constraints.maxWidth >= 860;
            final compactViewport = constraints.maxWidth < 600;
            return DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surfaceContainerLow.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(Radii.sm),
                border: Border.all(
                  color: colors.outlineVariant.withValues(alpha: 0.72),
                ),
              ),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: compactViewport ? Sp.x2 : Sp.x3,
                  vertical: compactViewport ? Sp.x1 : Sp.x3,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (wideTop)
                      Row(
                        children: [
                          Expanded(child: _buildSearchField(colors)),
                          const SizedBox(width: Sp.x3),
                          _buildPrimaryImportBar(),
                        ],
                      )
                    else if (compactViewport) ...[
                      Wrap(
                        spacing: 4,
                        runSpacing: 2,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          ui.FilledButton.icon(
                            onPressed: _busy
                                ? null
                                : () => _run(widget.onImportTvbox),
                            icon: const Icon(Icons.add, size: 18),
                            label: const Text('导入 TVBox'),
                          ),
                          ui.OutlinedButton(
                            onPressed: _busy ? null : _installJs,
                            child: const Text('安装 JS'),
                          ),
                          ui.OutlinedButton(
                            onPressed: _busy ? null : _importLive,
                            child: const Text('添加直播'),
                          ),
                          ..._filterControlItems(colors, showDivider: false),
                          ..._maintenanceControlItems(),
                        ],
                      ),
                      const SizedBox(height: 4),
                      _buildSearchField(colors),
                    ] else ...[
                      _buildSearchField(colors),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          ui.FilledButton.icon(
                            onPressed: _busy
                                ? null
                                : () => _run(widget.onImportTvbox),
                            icon: const Icon(Icons.add, size: 18),
                            label: const Text('导入 TVBox'),
                          ),
                          ui.OutlinedButton(
                            onPressed: _busy ? null : _installJs,
                            child: const Text('安装 JS'),
                          ),
                          ui.OutlinedButton(
                            onPressed: _busy ? null : _importLive,
                            child: const Text('添加直播'),
                          ),
                        ],
                      ),
                    ],
                    if (!compactViewport) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: Sp.x2),
                        child: ColoredBox(
                          color: colors.outlineVariant.withValues(alpha: 0.48),
                          child: const SizedBox(height: 1),
                        ),
                      ),
                      Wrap(
                        spacing: Sp.x2,
                        runSpacing: Sp.x2,
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Wrap(
                            spacing: 6,
                            runSpacing: Sp.x1,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: _filterControlItems(
                              colors,
                              showDivider: true,
                            ),
                          ),
                          Wrap(
                            spacing: Sp.x2,
                            runSpacing: Sp.x1,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: _maintenanceControlItems(),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        ),
        if (_selectedOrigin case final origin?) ...[
          const SizedBox(height: Sp.x2),
          DecoratedBox(
            key: const ValueKey('source-origin-summary'),
            decoration: BoxDecoration(
              color: colors.surfaceContainerHighest.withValues(alpha: 0.42),
              borderRadius: BorderRadius.circular(Radii.xs),
              border: Border.all(
                color: colors.outlineVariant.withValues(alpha: 0.78),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Sp.x3,
                vertical: Sp.x2,
              ),
              child: Wrap(
                spacing: Sp.x3,
                runSpacing: Sp.x1,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            AppIcons.hub_outlined,
                            size: 16,
                            color: colors.primary,
                          ),
                          const SizedBox(width: Sp.x2),
                          Flexible(
                            child: Text(
                              '${formatOriginShortName(origin)} · ${({...origin.providerIds, ...origin.relatedProviderIds}).length} 个源',
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                letterSpacing: 0,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      _originUpdateStatus(origin),
                    ],
                  ),
                  Wrap(
                    spacing: Sp.x2,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ui.TextButton(
                        key: const ValueKey('source-origin-update'),
                        onPressed: _busy ? null : () => _updateOrigin(origin),
                        child: const Text('订阅更新'),
                      ),
                      ui.TextButton(
                        key: const ValueKey('source-origin-edit'),
                        onPressed: _busy ? null : () => _editOrigin(origin),
                        child: const Text('编辑地址'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: Sp.x2),
      ],
    );
  }

  Future<void> _editRemark(ProviderManifest provider) async {
    final saved = await showAppDialog<String?>(
      context: context,
      builder: (_) => _SourceRemarkDialog(
        providerId: provider.id,
        title: sourceDisplayLabel(provider.name, providerId: provider.id),
        initialRemark: ProviderRemarks.of(provider.id),
      ),
    );
    if (saved != null) {
      ProviderRemarks.set(provider.id, saved);
      if (mounted) setState(() {});
    }
  }

  Future<void> _confirmAndRemoveProvider(ProviderManifest provider) async {
    final sharedOrigins = aggregateOriginsForProvider(
      provider.id,
      _catalog?.origins ?? const [],
    );
    if (sharedOrigins.length > 1) {
      final names = sharedOrigins.map((o) => o.label).toSet().join('、');
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (dialogContext) => AppDialogShell(
          title: '移除共享子源',
          subtitle: '该子源同时归属于多个订阅',
          fill: false,
          onClose: () => Navigator.of(dialogContext).pop(false),
          actions: Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
            children: [
              ui.TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              ui.FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('确认移除'),
              ),
            ],
          ),
          child: Text(
            '「${sourceDisplayLabel(provider.name, providerId: provider.id)}」被 $names 共享引用，移除后将同时从这些订阅中移除该子源。',
            style: const TextStyle(letterSpacing: 0),
          ),
        ),
      );
      if (confirmed != true) return;
    }
    await _run(() => widget.onRemoveProvider(provider));
  }

  Future<void> _showRequestDetails(
    ProviderManifest provider,
  ) => showAppDialog<void>(
    context: context,
    builder: (dialogContext) => AppDialogShell(
      title: '${sourceDisplayLabel(provider.name, providerId: provider.id)} · 请求记录',
      subtitle: '按操作显示最近结果，不代表整个源不可用',
      fill: false,
      onClose: () => Navigator.of(dialogContext).pop(),
      child: ListenableBuilder(
        listenable: SourceHealthStore.instance,
        builder: (context, _) {
          final records = SourceHealthStore.instance
              .snapshot(provider.id)
              .requests;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final record in records)
                Padding(
                  padding: const EdgeInsets.only(bottom: Sp.x3),
                  child: Text(
                    '${record.operation.label} · ${tvboxShortTime(record.checkedAt.millisecondsSinceEpoch ~/ 1000)}\n${record.failure?.safeSummary ?? '请求已完成'}',
                    style: TextStyle(
                      color: record.succeeded
                          ? null
                          : Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    ),
  );

  Future<void> _openPanAccountCenter() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const PanSettingsPage()),
    );
    if (mounted) await _load();
  }

  Future<void> _handleEditProvider(
    ProviderManifest provider,
    SourceOrigin? origin,
  ) async {
    if (_busy || isDemoProvider(provider.id)) return;
    if (provider.kind == 'js' || provider.kind == 'http') {
      await _run(() => widget.onEditProvider(provider));
      return;
    }
    final changed = await openManagedSourceConfigEditor(
      context,
      provider: provider,
      origin: origin,
    );
    if (changed && mounted) {
      widget.onSourcesChanged();
      await _load();
    }
  }

  Widget _sourceHealth(ProviderManifest provider) => ListenableBuilder(
    listenable: SourceHealthStore.instance,
    builder: (context, _) {
      final snapshot = SourceHealthStore.instance.snapshot(provider.id);
      final failure = snapshot.latestFailure;
      final checked = snapshot.lastCheckedAt;
      final colors = Theme.of(context).colorScheme;
      final isPersonalDrive = isBuiltinPersonalDriveProvider(provider.id);
      final needsPanAuth =
          isPersonalDrive &&
          (failure?.failure?.kind == 'unauthorized' ||
              (failure == null && checked == null));
      final color = needsPanAuth || failure == null
          ? colors.onSurfaceVariant
          : colors.error;
      final text = needsPanAuth
          ? '需在账号中心登录对应网盘账号后浏览与搜索'
          : failure != null
          ? '${failure.operation.label} · ${tvboxShortTime(failure.checkedAt.millisecondsSinceEpoch ~/ 1000)}\n${failure.failure?.safeSummary ?? '本次请求未完成'}'
          : checked == null
          ? SourceHealthStore.instance.projectionStale(provider.id)
              ? '配置已变更，等待列表刷新'
              : '暂无请求记录'
          : '最近请求已完成 · ${tvboxShortTime(checked.millisecondsSinceEpoch ~/ 1000)}';
      return Padding(
        key: ValueKey('source-last-request-${provider.id}'),
        padding: const EdgeInsets.only(top: Sp.x1),
        child: Text(
          text,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: FontSizes.cap,
            color: color,
            height: 1.35,
            letterSpacing: 0,
          ),
        ),
      );
    },
  );

  Widget _sourceBadges(
    ProviderManifest provider, {
    required bool isDemo,
    required bool isCatalogOnly,
  }) {
    final isPersonalDrive = isBuiltinPersonalDriveProvider(provider.id);
    final originBadges = aggregateOriginsForProvider(
      provider.id,
      _catalog?.origins ?? const [],
    );
    return ValueListenableBuilder<int>(
      valueListenable: SourceAvailabilityStore.revision,
      builder: (context, _, _) {
        final availability = isDemo || isCatalogOnly
            ? null
            : SourceAvailabilityStore.of(provider.id);
        final availabilityChip = _availabilityBadgeFor(provider.id, availability);
        final hasAny =
            isDemo ||
            isCatalogOnly ||
            isPersonalDrive ||
            originBadges.isNotEmpty ||
            availabilityChip != null;
        if (!hasAny) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(top: Sp.x1),
          child: Wrap(
            spacing: Sp.x1,
            runSpacing: Sp.x1,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (isDemo)
                _SourceMetaChip(
                  key: ValueKey('source-demo-badge-${provider.id}'),
                  label: '示例 · 仅查看',
                  tone: _SourceMetaTone.neutral,
                ),
              if (isCatalogOnly)
                _SourceMetaChip(
                  key: ValueKey('source-catalog-badge-${provider.id}'),
                  label: '推荐榜单 · 自动寻源',
                  tone: _SourceMetaTone.info,
                ),
              if (isPersonalDrive)
                _SourceMetaChip(
                  key: ValueKey('source-personal-drive-badge-${provider.id}'),
                  label: '个人网盘 · 内置实现',
                  tone: _SourceMetaTone.info,
                ),
              if (originBadges.length == 1)
                SourceOriginBadge(info: originBadges.first, compact: true)
              else if (originBadges.length == 2) ...[
                SourceOriginBadge(info: originBadges[0], compact: true),
                SourceOriginBadge(info: originBadges[1], compact: true),
              ] else if (originBadges.length > 2)
                SourceOriginBadge(
                  info: originBadges.first,
                  compact: true,
                  extraCount: originBadges.length - 1,
                ),
              if (availabilityChip != null) availabilityChip,
            ],
          ),
        );
      },
    );
  }

  Widget? _availabilityBadgeFor(
    String providerId,
    SourceAvailabilityResult? result,
  ) {
    if (result == null) return null;
    final (label, tone) = switch (result.status) {
      SourceAvailabilityStatus.available => (
        result.latencyMs != null ? '可用 ${result.latencyMs}ms' : '可用',
        _SourceMetaTone.success,
      ),
      SourceAvailabilityStatus.unavailable => ('不可用', _SourceMetaTone.danger),
      SourceAvailabilityStatus.loginRequired => ('需登录', _SourceMetaTone.warning),
      SourceAvailabilityStatus.catalogOnly ||
      SourceAvailabilityStatus.demoReadonly => ('', _SourceMetaTone.neutral),
    };
    if (label.isEmpty) return null;
    return _SourceMetaChip(
      key: ValueKey('source-availability-badge-$providerId'),
      label: label,
      tone: tone,
    );
  }

  Widget _sourceKindIcon(ProviderManifest provider, {required bool isCatalogOnly}) {
    final colors = Theme.of(context).colorScheme;
    final icon = switch (provider.kind) {
      'm3u_live' => AppIcons.live_tv_outlined,
      'js' => AppIcons.code,
      'http' => AppIcons.dns_outlined,
      'local' => AppIcons.folder_outlined,
      _ => isCatalogOnly
          ? AppIcons.movie_outlined
          : (provider.capabilities.live && !provider.capabilities.vod)
              ? AppIcons.live_tv_outlined
              : AppIcons.extension_outlined,
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(Radii.xs),
      ),
      child: SizedBox(
        width: 28,
        height: 28,
        child: Icon(icon, size: 15, color: colors.onSurfaceVariant),
      ),
    );
  }

  Widget _sourceRow(ProviderManifest provider, {bool stretch = false}) {
    final origin = _originOf(provider.id);
    final group = _groupOf(provider.id);
    final isDemo = isDemoProvider(provider.id);
    final isCatalogOnly = isCatalogOnlyProvider(provider);
    final followsSubscription =
        (origin != null && isTvboxSubscriptionOrigin(origin)) ||
        (_catalog?.origins.any(
              (parent) =>
                  isTvboxSubscriptionOrigin(parent) &&
                  parent.relatedProviderIds.contains(provider.id),
            ) ??
            false);
    final hasSubscriptionUpdate =
        origin != null && isTvboxSubscriptionOrigin(origin);
    final colors = Theme.of(context).colorScheme;
    return Padding(
      key: ValueKey('managed-source-row-${provider.id}'),
      padding: const EdgeInsets.only(bottom: Sp.x2),
      child: miuix.MiuixCard(
        key: ValueKey('managed-source-${provider.id}'),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Sp.x3, Sp.x3, Sp.x3, Sp.x2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: _sourceKindIcon(
                      provider,
                      isCatalogOnly: isCatalogOnly,
                    ),
                  ),
                  const SizedBox(width: Sp.x2),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _managedSourceTitle(
                          provider,
                          style: const TextStyle(
                            fontSize: FontSizes.base,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0,
                          ),
                        ),
                        _sourceBadges(
                          provider,
                          isDemo: isDemo,
                          isCatalogOnly: isCatalogOnly,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: Sp.x2),
                  Semantics(
                    container: true,
                    label: '启用 ${sourceDisplayLabel(provider.name, providerId: provider.id)}',
                    child: ui.Switch(
                      key: ValueKey('source-enabled-${provider.id}'),
                      value: isDemo ? false : provider.enabled,
                      onChanged: _busy || isDemo
                          ? null
                          : (value) => _change(() async {
                              final saved = await SourinApi.setProviderEnabled(
                                provider.id,
                                value,
                              );
                              if (!saved) throw StateError('源已不存在，请重新加载列表');
                            }),
                    ),
                  ),
                ],
              ),
              ValueListenableBuilder<int>(
                valueListenable: ProviderRemarks.revision,
                builder: (context, _, _) {
                  final remark = ProviderRemarks.of(provider.id);
                  if (remark.isEmpty) return const SizedBox.shrink();
                  return Padding(
                    padding: const EdgeInsets.only(top: Sp.x1),
                    child: Text(
                      '备注：$remark',
                      key: ValueKey('source-remark-${provider.id}'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.cap,
                        color: colors.primary,
                        letterSpacing: 0,
                      ),
                    ),
                  );
                },
              ),
              const SizedBox(height: Sp.x2),
              ValueListenableBuilder<DiscoverySnapshot?>(
                valueListenable: SourceDiscoveryService.current,
                builder: (context, snapshot, _) {
                  final discovered = _installedDiscoverySource(
                    snapshot,
                    provider.id,
                  );
                  final status = isDemo
                      ? '仅查看'
                      : (provider.enabled ? '已启用' : '已停用');
                  final live =
                      provider.capabilities.live && provider.kind != 'm3u_live'
                      ? ' · 直播'
                      : '';
                  final originText = sourceOriginDescription(
                    origin,
                    provider,
                    origins: _catalog?.origins ?? const [],
                    installedFromDiscovery: discovered != null,
                  );
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '$originText · $status$live',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: FontSizes.cap,
                          color: colors.onSurfaceVariant,
                          letterSpacing: 0,
                        ),
                      ),
                      if (isCatalogOnly)
                        Text(
                          '提供推荐榜单与片单浏览，点击影片后将自动匹配可用播放源',
                          key: ValueKey('source-catalog-hint-${provider.id}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            color: colors.onSurfaceVariant,
                            letterSpacing: 0,
                          ),
                        ),
                      if (isDemo)
                        Text(
                          '示例插件仅供查看源码参考，不可启用或编辑保存',
                          key: ValueKey('source-demo-hint-${provider.id}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            color: colors.onSurfaceVariant,
                            letterSpacing: 0,
                          ),
                        ),
                      if (followsSubscription)
                        Text(
                          '随聚合源更新',
                          key: ValueKey(
                            'source-follows-subscription-${provider.id}',
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            color: colors.onSurfaceVariant,
                            letterSpacing: 0,
                          ),
                        ),
                      if (discovered != null)
                        Text(
                          _githubOriginDescription(discovered),
                          key: ValueKey('source-github-origin-${provider.id}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            color: colors.primary,
                            letterSpacing: 0,
                          ),
                        ),
                    ],
                  );
                },
              ),
              if (!provider.working && provider.brokenReason != null)
                Padding(
                  padding: const EdgeInsets.only(top: Sp.x1),
                  child: Text(
                    provider.brokenReason!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: colors.error,
                      letterSpacing: 0,
                    ),
                  ),
                ),
              _sourceHealth(provider),
              ListenableBuilder(
                listenable: SourceHealthStore.instance,
                builder: (context, _) {
                  final result = _homeRetryResults[provider.id];
                  final token = _homeRetryConfigurations[provider.id];
                  if (result == null ||
                      (token != null &&
                        !SourceHealthStore.instance.isConfigurationCurrent(token))) {
                    return const SizedBox.shrink();
                  }
                  return Padding(
                    key: ValueKey('source-home-retry-result-${provider.id}'),
                    padding: const EdgeInsets.only(top: Sp.x1),
                    child: Text(
                      result.message,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: FontSizes.cap),
                    ),
                  );
                },
              ),
              if (stretch) const Spacer(),
              Padding(
                padding: const EdgeInsets.only(top: Sp.x2),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border(
                      top: BorderSide(
                        color: colors.outlineVariant.withValues(alpha: 0.55),
                      ),
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.only(top: Sp.x2),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              if (isDemo)
                                _CompactSourceActionButton(
                                  key: ValueKey(
                                    'source-view-demo-${provider.id}',
                                  ),
                                  icon: AppIcons.code,
                                  label: '查看源码',
                                  outlined: true,
                                  onPressed: _busy
                                      ? null
                                      : () => _openDemoSourceViewer(provider),
                                )
                              else ...[
                                _CompactSourceActionButton(
                                  key: ValueKey(
                                    'source-configure-${provider.id}',
                                  ),
                                  icon: AppIcons.tune,
                                  label: '配置',
                                  outlined: true,
                                  onPressed: _busy
                                      ? null
                                      : () async {
                                          await widget.onConfigureProvider(
                                            provider,
                                          );
                                          if (mounted) await _load();
                                        },
                                ),
                                _CompactSourceActionButton(
                                  key: ValueKey(
                                    'source-edit-${provider.id}',
                                  ),
                                  icon: AppIcons.edit_outlined,
                                  label: '编辑',
                                  outlined: true,
                                  onPressed: _busy
                                      ? null
                                      : () => _handleEditProvider(
                                          provider,
                                          origin,
                                        ),
                                ),
                              ],
                              if (isBuiltinPersonalDriveProvider(provider.id))
                                _CompactSourceActionButton(
                                  key: ValueKey(
                                    'source-pan-login-${provider.id}',
                                  ),
                                  icon: AppIcons.login,
                                  label: '去登录',
                                  onPressed: _busy
                                      ? null
                                      : _openPanAccountCenter,
                                )
                              else if (hasSubscriptionUpdate)
                                _CompactSourceActionButton(
                                  key: ValueKey(
                                    'source-update-origin-${provider.id}',
                                  ),
                                  icon: AppIcons.refresh,
                                  label: '更新聚合源',
                                  onPressed: _busy
                                      ? null
                                      : () => _updateOrigin(origin),
                                )
                              else
                                _CompactSourceActionButton(
                                  key: ValueKey(
                                    'source-remark-edit-${provider.id}',
                                  ),
                                  icon: AppIcons.chat_bubble_outline,
                                  label: '备注',
                                  onPressed: _busy
                                      ? null
                                      : () => _editRemark(provider),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        ListenableBuilder(
                          listenable: SourceHealthStore.instance,
                          builder: (context, _) {
                            final checked = SourceHealthStore.instance
                                .snapshot(provider.id)
                                .lastCheckedAt;
                            return AppMenuButton<String>(
                              key: ValueKey('source-more-${provider.id}'),
                              tooltip: '源操作',
                              icon: AppIcons.more_horiz,
                              iconSize: 16,
                              compact: true,
                              buttonSize: 28,
                              items: [
                                if (isDemo)
                                  const AppMenuItem(
                                    value: 'view-demo',
                                    label: '查看源码',
                                    icon: AppIcons.code,
                                  )
                                else
                                  AppMenuItem(
                                    value: 'edit-provider',
                                    label: provider.kind == 'js'
                                        ? '编辑 JS'
                                        : provider.kind == 'http'
                                        ? '编辑 HTTP'
                                        : '编辑源',
                                    icon: AppIcons.edit_outlined,
                                    enabled: !_busy,
                                  ),
                                if (isBuiltinPersonalDriveProvider(provider.id))
                                  AppMenuItem(
                                    value: 'pan-login',
                                    label: '账号中心登录',
                                    icon: AppIcons.login,
                                    enabled: !_busy,
                                  ),
                                const AppMenuItem(
                                  value: 'remark',
                                  label: '编辑备注',
                                  icon: AppIcons.chat_bubble_outline,
                                ),
                                if (checked != null)
                                  const AppMenuItem(
                                    value: 'request-details',
                                    label: '请求详情',
                                    icon: AppIcons.receipt_long_outlined,
                                  ),
                                if (!isDemo &&
                                    !isCatalogOnly &&
                                    widget.onRetryHomeFailures != null &&
                                    provider.capabilities.vod)
                                  AppMenuItem(
                                    value: 'retry-home',
                                    label: _retryingHomeSource == provider.id
                                        ? '正在重试首页失败项…'
                                        : '重试首页失败项',
                                    icon: AppIcons.refresh,
                                    enabled:
                                        !_busy && _retryingHomeSource == null,
                                  ),
                                if (origin != null)
                                  AppMenuItem(
                                    value: 'edit-origin',
                                    label: origin.backupUrls.isEmpty
                                        ? '主地址与备用地址'
                                        : '地址 · ${origin.backupUrls.length} 个备用',
                                    icon: AppIcons.link,
                                    enabled: !_busy,
                                  ),
                                if (group != null)
                                  AppMenuItem(
                                    value: 'select-providers',
                                    label:
                                        '提供方 ${group.selectedProviderIds.length}/${group.providerIds.length}',
                                    icon: AppIcons.hub_outlined,
                                    enabled: !_busy,
                                  ),
                                const AppMenuItem(
                                  value: 'remove',
                                  label: '移除源',
                                  icon: AppIcons.delete_outline,
                                  danger: true,
                                ),
                              ],
                              onSelected: (value) {
                                if (value == 'view-demo') {
                                  unawaited(_openDemoSourceViewer(provider));
                                } else if (value == 'pan-login') {
                                  unawaited(_openPanAccountCenter());
                                } else if (value == 'remark') {
                                  unawaited(_editRemark(provider));
                                } else if (value == 'request-details') {
                                  unawaited(_showRequestDetails(provider));
                                } else if (value == 'retry-home') {
                                  unawaited(_retryHomeFailures(provider));
                                } else if (value == 'edit-origin' &&
                                    origin != null) {
                                  unawaited(_editOrigin(origin));
                                } else if (value == 'select-providers' &&
                                    group != null) {
                                  unawaited(_selectProviders(group));
                                } else if (value == 'edit-provider') {
                                  unawaited(
                                    _handleEditProvider(provider, origin),
                                  );
                                } else if (value == 'remove') {
                                  unawaited(
                                    _confirmAndRemoveProvider(provider),
                                  );
                                }
                              },
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _groupHeader(_ManagedSourceGroup group) {
    final colors = Theme.of(context).colorScheme;
    final collapsed = _collapsedGroupKeys.contains(group.groupKey);
    final enabledCount = group.providers
        .where((p) => !isDemoProvider(p.id) && p.enabled)
        .length;
    final showHost =
        group.hostLabel.isNotEmpty &&
        group.hostLabel.toLowerCase() != group.title.toLowerCase();
    return Padding(
      key: ValueKey('source-group-header-${group.groupKey}'),
      padding: const EdgeInsets.only(top: Sp.x2, bottom: Sp.x2),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surfaceContainerHighest.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(Radii.xs),
          border: Border.all(color: colors.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Sp.x3,
            vertical: Sp.x2,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(
                spacing: Sp.x2,
                runSpacing: Sp.x1,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      key: ValueKey('source-group-toggle-${group.groupKey}'),
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() {
                        if (collapsed) {
                          _collapsedGroupKeys.remove(group.groupKey);
                        } else {
                          _collapsedGroupKeys.add(group.groupKey);
                        }
                      }),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: Sp.x1),
                        child: Wrap(
                          spacing: Sp.x2,
                          runSpacing: Sp.x1,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Icon(
                              collapsed
                                  ? Icons.chevron_right
                                  : Icons.expand_more,
                              size: 20,
                              color: colors.onSurfaceVariant,
                            ),
                            if (group.badgeInfo != null)
                              SourceOriginBadge(
                                info: group.badgeInfo!,
                                compact: false,
                                maxWidth: 180,
                              )
                            else
                              Icon(
                                AppIcons.folder_outlined,
                                size: 16,
                                color: colors.onSurfaceVariant,
                              ),
                            Text(
                              group.title,
                              style: TextStyle(
                                fontSize: FontSizes.base,
                                fontWeight: FontWeight.w600,
                                color: colors.onSurface,
                                letterSpacing: 0,
                              ),
                            ),
                            if (showHost)
                              Text(
                                group.hostLabel,
                                style: TextStyle(
                                  fontSize: FontSizes.cap,
                                  color: colors.onSurfaceVariant,
                                  letterSpacing: 0,
                                ),
                              ),
                            Text(
                              '已启用 $enabledCount/${group.providers.length}',
                              key: ValueKey(
                                'source-group-count-${group.groupKey}',
                              ),
                              style: TextStyle(
                                fontSize: FontSizes.cap,
                                color: colors.onSurfaceVariant,
                                letterSpacing: 0,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  Wrap(
                    spacing: Sp.x1,
                    runSpacing: Sp.x1,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ui.TextButton(
                        key: ValueKey(
                          'source-group-enable-${group.groupKey}',
                        ),
                        onPressed: _busy
                            ? null
                            : () => _batchSetGroupEnabled(group, true),
                        child: const Text('整组启用'),
                      ),
                      ui.TextButton(
                        key: ValueKey(
                          'source-group-disable-${group.groupKey}',
                        ),
                        onPressed: _busy
                            ? null
                            : () => _batchSetGroupEnabled(group, false),
                        child: const Text('整组停用'),
                      ),
                      if (group.origin != null)
                        ui.TextButton(
                          key: ValueKey(
                            'source-group-update-${group.origin!.id}',
                          ),
                          onPressed: _busy
                              ? null
                              : () => _updateOrigin(group.origin!),
                          child: const Text('订阅更新'),
                        ),
                    ],
                  ),
                ],
              ),
              if (group.origin != null)
                _originInlineStatus(
                  group.origin!,
                  keySuffix: 'group-${group.origin!.id}',
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCardRow(List<ProviderManifest> rowProviders, int columns, Key key) {
    if (columns == 1) return _sourceRow(rowProviders.first);
    return IntrinsicHeight(
      key: key,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var column = 0; column < columns; column++) ...[
            if (column > 0) const SizedBox(width: Sp.x3),
            Expanded(
              child: column < rowProviders.length
                  ? _sourceRow(rowProviders[column], stretch: true)
                  : const SizedBox.shrink(),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final origin = _selectedOrigin;
    final visible = managedSourceList(
      _providers,
      type: _type,
      status: _status,
      query: _query,
      origin: origin,
    );
    // On touch-sized pages the multi-row filters must share the scroll area
    // with results, so a soft keyboard cannot consume the whole list viewport.
    final scrollFilters = Layout.isNarrow(MediaQuery.sizeOf(context).width);
    final groupedMode = _viewMode == ManagedSourceViewMode.grouped;
    final subscriptions =
        !groupedMode && _originId == null && _query.trim().isEmpty
            ? (_catalog?.origins ?? <SourceOrigin>[])
                .where(isTvboxSubscriptionOrigin)
                .toList()
            : <SourceOrigin>[];
    final hasSubscriptionDisclosure =
        subscriptions.length > _inlineSubscriptionLimit;
    final shownSubscriptions = hasSubscriptionDisclosure && !_subscriptionsExpanded
        ? const <SourceOrigin>[]
        : subscriptions;
    final filterCount = scrollFilters ? 1 : 0;
    final subscriptionStart = filterCount + (hasSubscriptionDisclosure ? 1 : 0);
    final statusIndex = subscriptionStart + shownSubscriptions.length;
    final rowStart = statusIndex + 1;
    return SettingsSubPage(
      title: '源',
      subtitle: '启用、来源与地址 · 调整后立即应用到首页和搜索',
      pinnedHeader: scrollFilters ? null : _filters(),
      scrollBody: LayoutBuilder(
        builder: (context, constraints) {
          final columns = ReorderableCardGrid.columnsFor(constraints.maxWidth);
          final groupedEntries = <_GroupedListEntry>[];
          if (groupedMode) {
            for (final group in _buildSourceGroups(visible)) {
              groupedEntries.add(_GroupedHeaderEntry(group));
              if (_collapsedGroupKeys.contains(group.groupKey)) continue;
              for (var i = 0; i < group.providers.length; i += columns) {
                final end = math.min(i + columns, group.providers.length);
                groupedEntries.add(
                  _GroupedCardsRowEntry(
                    groupKey: group.groupKey,
                    providers: group.providers.sublist(i, end),
                  ),
                );
              }
            }
          }
          final contentRows = groupedMode
              ? groupedEntries.length
              : (visible.length + columns - 1) ~/ columns;
          final rowIndices = <Key, int>{
            if (hasSubscriptionDisclosure)
              const ValueKey('source-subscriptions-disclosure'): filterCount,
            for (var index = 0; index < shownSubscriptions.length; index++)
              ValueKey('subscription-overview-${shownSubscriptions[index].id}'):
                  subscriptionStart + index,
            if (groupedMode)
              for (var index = 0; index < groupedEntries.length; index++)
                groupedEntries[index].listKey: rowStart + index
            else
              for (var index = 0; index < visible.length; index += columns)
                ValueKey('managed-source-row-${visible[index].id}'):
                    index ~/ columns + rowStart,
          };
          return ListView.builder(
            key: const PageStorageKey('source-manager-list'),
            padding: EdgeInsets.only(bottom: Sp.bottomBarInset),
            itemCount: contentRows + rowStart,
            findChildIndexCallback: (key) =>
                scrollFilters && key == const ValueKey('source-manager-filters')
                ? 0
                : key == const ValueKey('source-manager-status')
                ? rowStart - 1
                : rowIndices[key],
            itemBuilder: (context, index) {
              if (scrollFilters && index == 0) {
                return KeyedSubtree(
                  key: const ValueKey('source-manager-filters'),
                  child: _filters(),
                );
              }
              if (hasSubscriptionDisclosure && index == filterCount) {
                return Align(
                  key: const ValueKey('source-subscriptions-disclosure'),
                  alignment: Alignment.centerLeft,
                  child: Semantics(
                    expanded: _subscriptionsExpanded,
                    child: ui.TextButton.icon(
                      onPressed: () => setState(
                        () => _subscriptionsExpanded = !_subscriptionsExpanded,
                      ),
                      icon: Icon(_subscriptionsExpanded
                          ? Icons.expand_less : Icons.expand_more),
                      label: Text('聚合订阅（${subscriptions.length}）'),
                    ),
                  ),
                );
              }
              if (index < statusIndex) {
                return _subscriptionRow(shownSubscriptions[index - subscriptionStart]);
              }
              if (index >= rowStart) {
                if (groupedMode) {
                  final entry = groupedEntries[index - rowStart];
                  return switch (entry) {
                    _GroupedHeaderEntry(:final group) => _groupHeader(group),
                    _GroupedCardsRowEntry(:final providers, :final listKey) =>
                      _buildCardRow(providers, columns, listKey),
                  };
                }
                final first = (index - rowStart) * columns;
                if (columns == 1) return _sourceRow(visible[first]);
                final end = math.min(first + columns, visible.length);
                return _buildCardRow(
                  visible.sublist(first, end),
                  columns,
                  ValueKey('managed-source-row-${visible[first].id}'),
                );
              }
              return Column(
                key: const ValueKey('source-manager-status'),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_loading || _busy)
                    TickerMode(
                      // Import/edit dialogs own their progress while covering this page.
                      enabled: ModalRoute.isCurrentOf(context) ?? true,
                      child: const miuix.MiuixLinearProgressIndicator(),
                    ),
                  if (widget.activity != null) widget.activity!,
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: Sp.x3),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _error!,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                          const SizedBox(height: Sp.x2),
                          ui.TextButton(
                            key: const ValueKey('source-manager-retry'),
                            onPressed: _loading || _busy ? null : _retryLoad,
                            child: const Text('重试'),
                          ),
                        ],
                      ),
                    ),
                  if (!_loading && _error == null && visible.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(Sp.x6),
                      child: Text('没有匹配的源'),
                    ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

/// A searchable dropdown is scoped to the anchor's overlay. The field and
/// results remain in one popover instead of navigating to another screen.
class SearchableSourceOriginPicker extends StatelessWidget {
  const SearchableSourceOriginPicker({
    super.key,
    required this.origins,
    required this.selected,
    required this.onSelected,
  });
  final List<SourceOrigin> origins;
  final String? selected;
  final ValueChanged<String?> onSelected;

  @override
  Widget build(BuildContext context) => Builder(
    builder: (anchor) {
      final subscriptions = origins
          .where(isTvboxSubscriptionOrigin)
          .toList(growable: false);
      final selectedOrigin = subscriptions
          .where((o) => o.id == selected)
          .firstOrNull;
      final label = selectedOrigin == null
          ? '全部聚合来源'
          : formatOriginShortName(selectedOrigin);
      return ui.OutlinedButton(
        key: const ValueKey('source-origin-picker'),
        onPressed: () async {
          final box = anchor.findRenderObject() as RenderBox?;
          final overlay =
              Overlay.of(anchor).context.findRenderObject() as RenderBox?;
          if (box == null || overlay == null) return;
          final rect =
              box.localToGlobal(Offset.zero, ancestor: overlay) & box.size;
          final themes = InheritedTheme.capture(
            from: context,
            to: Navigator.of(context, rootNavigator: true).context,
          );
          final id = await showGeneralDialog<String>(
            context: context,
            barrierColor: Colors.transparent,
            transitionDuration: Duration.zero,
            pageBuilder: (_, __, ___) => themes.wrap(
              _SourceOriginPopup(
                anchor: rect,
                origins: subscriptions,
                selected: selected,
              ),
            ),
          );
          if (id != null) onSelected(id.isEmpty ? null : id);
        },
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(letterSpacing: 0),
              ),
            ),
            const Icon(Icons.arrow_drop_down),
          ],
        ),
      );
    },
  );
}

class _SourceOriginPopup extends StatefulWidget {
  const _SourceOriginPopup({
    required this.anchor,
    required this.origins,
    required this.selected,
  });
  final Rect anchor;
  final List<SourceOrigin> origins;
  final String? selected;
  @override
  State<_SourceOriginPopup> createState() => _SourceOriginPopupState();
}

class _SourceOriginPopupState extends State<_SourceOriginPopup> {
  bool _show = true;
  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final viewport = Rect.fromLTRB(
      math.max(media.viewPadding.left, media.viewInsets.left),
      math.max(media.viewPadding.top, media.viewInsets.top),
      media.size.width -
          math.max(media.viewPadding.right, media.viewInsets.right),
      media.size.height -
          math.max(media.viewPadding.bottom, media.viewInsets.bottom),
    );
    return miuix.MiuixWindowListPopup(
      show: _show,
      anchorBounds: widget.anchor,
      alignment: miuix.MiuixPopupAlign.start,
      // The window-level host uses its root overlay's full-screen MediaQuery.
      // Keep this editor's popup inside the actual keyboard-free viewport.
      popupPositionProvider: _SourceOriginPopupPositionProvider(viewport),
      enableWindowDim: false,
      maxHeight: math.max(
        miuix.MiuixListPopupDefaults.minPopupHeight,
        viewport.height - Sp.x6,
      ),
      minWidth: 280,
      onDismissRequest: () => setState(() => _show = false),
      onDismissFinished: () {
        if (mounted) Navigator.of(context).pop();
      },
      surfaceBuilder: (_, __, child) => miuix.MiuixCard(child: child),
      content: Padding(
        padding: const EdgeInsets.all(Sp.x3),
        child: _OriginSearchResults(
          origins: widget.origins,
          selected: widget.selected,
        ),
      ),
    );
  }
}

class _SourceOriginPopupPositionProvider
    implements miuix.MiuixPopupPositionProvider {
  const _SourceOriginPopupPositionProvider(this.viewport);
  final Rect viewport;

  @override
  EdgeInsetsGeometry get margins =>
      miuix.MiuixListPopupDefaults.dropdownPosition.margins;

  @override
  Offset calculatePosition({
    required Rect anchorBounds,
    required Rect windowBounds,
    required TextDirection textDirection,
    required Size popupContentSize,
    required EdgeInsets popupMargin,
    required miuix.MiuixPopupAlign alignment,
  }) => miuix.MiuixListPopupDefaults.dropdownPosition.calculatePosition(
    anchorBounds: anchorBounds,
    windowBounds: windowBounds.intersect(viewport),
    textDirection: textDirection,
    popupContentSize: popupContentSize,
    popupMargin: popupMargin,
    alignment: alignment,
  );
}

class _OriginSearchResults extends StatefulWidget {
  const _OriginSearchResults({required this.origins, required this.selected});
  final List<SourceOrigin> origins;
  final String? selected;
  @override
  State<_OriginSearchResults> createState() => _OriginSearchResultsState();
}

class _OriginSearchResultsState extends State<_OriginSearchResults> {
  String _query = '';
  @override
  Widget build(BuildContext context) {
    final query = _query.trim().toLowerCase();
    final matches = widget.origins
        .where((o) {
          if (query.isEmpty) return true;
          final shortName = formatOriginShortName(o);
          return '$shortName ${o.name} ${o.primaryUrl} ${o.kind}'
              .toLowerCase()
              .contains(query);
        })
        .toList();
    return SizedBox(
      width: 280,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ui.TextField(
            autofocus: true,
            onChanged: (value) => setState(() => _query = value),
            decoration: const InputDecoration(
              hintText: '搜索聚合来源',
              border: InputBorder.none,
            ),
          ),
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 280),
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    ui.ListTile(
                      title: const Text('全部聚合来源'),
                      onTap: () => Navigator.of(context).pop(''),
                    ),
                    for (final origin in matches) () {
                      final shortName = formatOriginShortName(origin);
                      final host = Uri.tryParse(origin.primaryUrl.trim())?.host ?? '';
                      final showHost = host.isNotEmpty &&
                          host.toLowerCase() != shortName.toLowerCase();
                      final count = {
                        ...origin.providerIds,
                        ...origin.relatedProviderIds,
                      }.length;
                      final subtitle = showHost
                          ? '$host · $count 个源'
                          : '${origin.kind.toUpperCase()} · $count 个源';
                      return ui.ListTile(
                        key: ValueKey('source-origin-option-${origin.id}'),
                        title: Text(
                          shortName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(letterSpacing: 0),
                        ),
                        subtitle: Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(letterSpacing: 0),
                        ),
                        trailing: origin.id == widget.selected
                            ? const Icon(Icons.check)
                            : null,
                        onTap: () => Navigator.of(context).pop(origin.id),
                      );
                    }(),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class SourceAddressDialog extends StatefulWidget {
  const SourceAddressDialog({
    super.key,
    required this.origin,
    this.title = '来源与地址',
    this.onSave,
  });
  final SourceOrigin origin;
  final String title;
  final Future<void> Function(
    String name,
    String primary,
    List<String> backups,
  )?
  onSave;
  @override
  State<SourceAddressDialog> createState() => _SourceAddressDialogState();
}

class _SourceAddressDialogState extends State<SourceAddressDialog> {
  late final _name = TextEditingController(text: widget.origin.name);
  late final _primary = TextEditingController(text: widget.origin.primaryUrl);
  late final _backups = TextEditingController(
    text: widget.origin.backupUrls.join('\n'),
  );
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _primary.dispose();
    _backups.dispose();
    super.dispose();
  }

  bool get _dirty =>
      _name.text != widget.origin.name ||
      _primary.text != widget.origin.primaryUrl ||
      _backups.text != widget.origin.backupUrls.join('\n');
  bool _confirmingClose = false;

  Future<void> _requestClose() async {
    if (_saving || _confirmingClose) return;
    _confirmingClose = true;
    final discard = !_dirty || await confirmSourceDraftDiscard(context);
    _confirmingClose = false;
    if (discard && mounted) Navigator.of(context).pop();
  }

  Future<void> _save() async {
    if (_saving) return;
    final backups = sourceBackupUrls(_backups.text);
    if (backups.length > 8) {
      setState(() => _error = '备用地址最多 8 个');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (widget.onSave != null) {
        await widget.onSave!(_name.text.trim(), _primary.text.trim(), backups);
      } else {
        await SourinApi.sourceCatalogSetOrigin(
          widget.origin.id,
          name: _name.text.trim(),
          primaryUrl: _primary.text.trim(),
          backupUrls: backups,
        );
      }
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted)
        setState(() {
          _saving = false;
          _error = userErrorText(e);
        });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<bool>(
    canPop: !_saving && !_dirty,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) _requestClose();
    },
    child: AppDialogShell(
      title: widget.title,
      subtitle: '主地址不可用时，按顺序尝试备用地址',
      fill: false,
      onClose: _requestClose,
      closeEnabled: !_saving,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SourceAddressFields(
            name: _name,
            primary: _primary,
            backups: _backups,
            enabled: !_saving,
            onChanged: () => setState(() {}),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: Sp.x3),
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
      actions: Wrap(
        spacing: Sp.x2,
        runSpacing: Sp.x2,
        children: [
          ui.TextButton(
            onPressed: _saving ? null : _requestClose,
            child: const Text('取消'),
          ),
          ui.FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '正在保存…' : '保存'),
          ),
        ],
      ),
    ),
  );
}

class _SourceRemarkDialog extends StatefulWidget {
  const _SourceRemarkDialog({
    required this.providerId,
    required this.title,
    required this.initialRemark,
  });

  final String providerId;
  final String title;
  final String initialRemark;

  @override
  State<_SourceRemarkDialog> createState() => _SourceRemarkDialogState();
}

class _SourceRemarkDialogState extends State<_SourceRemarkDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialRemark,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AppDialogShell(
    title: '${widget.title} · 备注',
    subtitle: '自定义备注仅用于界面识别与搜索，不影响源配置',
    fill: false,
    onClose: () => Navigator.of(context).pop(),
    child: ui.TextField(
      key: ValueKey('source-remark-input-${widget.providerId}'),
      controller: _controller,
      autofocus: true,
      semanticLabel: '源备注',
      decoration: const InputDecoration(
        hintText: '输入备注（最多 60 字，留空清除）',
      ),
      onSubmitted: (v) => Navigator.of(context).pop(v),
    ),
    actions: Wrap(
      spacing: Sp.x2,
      runSpacing: Sp.x2,
      children: [
        ui.TextButton(
          onPressed: () => Navigator.of(context).pop(''),
          child: const Text('清除'),
        ),
        ui.TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        ui.FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: const Text('保存'),
        ),
      ],
    ),
  );
}

class SourceProvidersDialog extends StatefulWidget {
  const SourceProvidersDialog({
    super.key,
    required this.group,
    required this.providers,
    required this.origins,
    required this.onSave,
  });
  final SourceOriginGroup group;
  final List<ProviderManifest> providers;
  final List<SourceOrigin> origins;
  final Future<void> Function(List<String>) onSave;
  @override
  State<SourceProvidersDialog> createState() => _SourceProvidersDialogState();
}

class _SourceProvidersDialogState extends State<SourceProvidersDialog> {
  late final Set<String> _selected = widget.group.selectedProviderIds.toSet();
  bool _saving = false;
  String? _error;

  void _setProviderSelected(String id, bool value) {
    if (_saving) return;
    setState(() => value ? _selected.add(id) : _selected.remove(id));
  }

  Widget _providerChoice(String id) {
    final matchedOrigin = widget.origins
        .where((origin) => origin.providerIds.contains(id))
        .firstOrNull;
    final title = matchedOrigin == null
        ? id
        : isTvboxSubscriptionOrigin(matchedOrigin)
        ? formatOriginShortName(matchedOrigin)
        : (matchedOrigin.name.trim().isEmpty ? id : matchedOrigin.name.trim());
    final summary = widget.providers
        .where((provider) => provider.id == id)
        .firstOrNull
        ?.name;
    final selected = _selected.contains(id);
    // One stable labelled switch owns accessibility across pending saves.
    // The package row/pressable/switch otherwise merge differently when disabled.
    return Semantics(
      container: true,
      label: summary == null || summary.isEmpty ? title : '$title\n$summary',
      toggled: selected,
      enabled: !_saving,
      onTap: _saving ? null : () => _setProviderSelected(id, !selected),
      child: ExcludeSemantics(
        child: miuix.MiuixSwitchPreference(
          key: ValueKey('source-provider-choice-$id'),
          title: title,
          summary: summary,
          value: selected,
          enabled: !_saving,
          onChanged: (value) => _setProviderSelected(id, value),
        ),
      ),
    );
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSave(
        widget.group.providerIds.where(_selected.contains).toList(),
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = userErrorText(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AppDialogShell(
      title: '${sourceDisplayLabel(widget.group.name)} · 提供方',
      subtitle: '可选一个或多个；全部取消会关闭这个源',
      onClose: () => Navigator.of(context).pop(),
      closeEnabled: !_saving,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              ui.TextButton(
                onPressed: _saving
                    ? null
                    : () => setState(
                        () => _selected.addAll(widget.group.providerIds),
                      ),
                child: const Text('全部启用'),
              ),
              ui.TextButton(
                onPressed: _saving ? null : () => setState(_selected.clear),
                child: const Text('全部关闭'),
              ),
            ],
          ),
          for (final id in widget.group.providerIds) _providerChoice(id),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: Sp.x3),
              child: Text(
                _error!,
                key: const ValueKey('source-providers-error'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
      actions: ui.FilledButton(
        onPressed: _saving ? null : _save,
        child: Text(_saving ? '正在保存…' : '保存'),
      ),
    ),
  );
}

class _ManagedSourceGroup {
  const _ManagedSourceGroup({
    required this.groupKey,
    required this.title,
    required this.hostLabel,
    required this.origin,
    required this.badgeInfo,
    required this.providers,
  });

  final String groupKey;
  final String title;
  final String hostLabel;
  final SourceOrigin? origin;
  final SourceOriginBadgeInfo? badgeInfo;
  final List<ProviderManifest> providers;
}

sealed class _GroupedListEntry {
  const _GroupedListEntry();
  Key get listKey;
}

class _GroupedHeaderEntry extends _GroupedListEntry {
  const _GroupedHeaderEntry(this.group);
  final _ManagedSourceGroup group;

  @override
  Key get listKey => ValueKey('source-group-header-${group.groupKey}');
}

class _GroupedCardsRowEntry extends _GroupedListEntry {
  const _GroupedCardsRowEntry({
    required this.groupKey,
    required this.providers,
  });

  final String groupKey;
  final List<ProviderManifest> providers;

  @override
  Key get listKey =>
      ValueKey('managed-group-row-$groupKey-${providers.first.id}');
}

class _CompactSourceActionButton extends StatelessWidget {
  const _CompactSourceActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.outlined = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool outlined;

  static const double _height = 28;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final baseColors = miuix.MiuixButtonDefaults.buttonColors(context);
    final buttonColors = outlined
        ? miuix.MiuixButtonColors(
            color: colors.surfaceContainerLow,
            disabledColor: baseColors.disabledColor,
            contentColor: colors.onSurface,
            disabledContentColor: baseColors.disabledContentColor,
          )
        : miuix.MiuixButtonColors(
            color: colors.surfaceContainerHighest.withValues(alpha: 0.6),
            disabledColor: baseColors.disabledColor,
            contentColor: colors.onSurfaceVariant,
            disabledContentColor: baseColors.disabledContentColor,
          );
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: ShapeDecoration(
        shape: miuix.MiuixSquircleBorder(
          cornerRadius: Radii.xs,
          side: outlined
              ? BorderSide(color: colors.outlineVariant.withValues(alpha: 0.9))
              : BorderSide.none,
        ),
      ),
      child: miuix.MiuixButton(
        onPressed: onPressed,
        minWidth: 0,
        minHeight: _height,
        cornerRadius: Radii.xs,
        insideMargin: const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
        colors: buttonColors,
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13),
              const SizedBox(width: 4),
              Text(
                label,
                maxLines: 1,
                softWrap: false,
                textHeightBehavior: const TextHeightBehavior(
                  applyHeightToFirstAscent: false,
                  applyHeightToLastDescent: false,
                  leadingDistribution: TextLeadingDistribution.even,
                ),
                style: const TextStyle(
                  fontSize: FontSizes.cap,
                  height: 1.0,
                  fontWeight: FontWeight.w500,
                  leadingDistribution: TextLeadingDistribution.even,
                  letterSpacing: 0,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _SourceMetaTone { neutral, info, success, warning, danger }

class _SourceMetaChip extends StatelessWidget {
  const _SourceMetaChip({
    super.key,
    required this.label,
    required this.tone,
  });

  final String label;
  final _SourceMetaTone tone;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final (fg, bg) = switch (tone) {
      _SourceMetaTone.neutral => (
        colors.onSurfaceVariant,
        colors.surfaceContainerHighest,
      ),
      _SourceMetaTone.info =>
        dark
            ? (const Color(0xFF7DD3FC), const Color(0xFF132A3A))
            : (const Color(0xFF0369A1), const Color(0xFFE0F2FE)),
      _SourceMetaTone.success =>
        dark
            ? (const Color(0xFF6BE09B), const Color(0xFF143020))
            : (const Color(0xFF15803D), const Color(0xFFE6F6EC)),
      _SourceMetaTone.warning =>
        dark
            ? (const Color(0xFFFCD34D), const Color(0xFF332610))
            : (const Color(0xFF92400E), const Color(0xFFFEF3C7)),
      _SourceMetaTone.danger =>
        dark
            ? (const Color(0xFFFCA5A5), const Color(0xFF3A181B))
            : (const Color(0xFFB91C1C), const Color(0xFFFEE2E2)),
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: fg,
            height: 1.2,
            letterSpacing: 0,
          ),
        ),
      ),
    );
  }
}

class _SourceViewModeSwitch extends StatelessWidget {
  const _SourceViewModeSwitch({
    required this.value,
    required this.onChanged,
  });

  final ManagedSourceViewMode value;
  final ValueChanged<ManagedSourceViewMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final mode in ManagedSourceViewMode.values)
              Semantics(
                button: true,
                selected: value == mode,
                label: mode.label,
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    key: ValueKey('source-view-mode-${mode.name}'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onChanged(mode),
                    child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: value == mode
                          ? colors.primaryContainer
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Sp.x2,
                        vertical: 4,
                      ),
                      child: Text(
                        mode.label,
                        style: TextStyle(
                          fontSize: FontSizes.cap,
                          fontWeight: value == mode
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: value == mode
                              ? colors.onPrimaryContainer
                              : colors.onSurfaceVariant,
                          letterSpacing: 0,
                        ),
                      ),
                    ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class SourceOrderPage extends StatefulWidget {
  const SourceOrderPage({
    super.key,
    required this.providers,
    required this.origins,
    required this.onSaved,
    this.onSortBySpeed,
  });
  final List<ProviderManifest> providers;
  final List<SourceOrigin> origins;
  final VoidCallback onSaved;
  final Future<void> Function()? onSortBySpeed;
  @override
  State<SourceOrderPage> createState() => _SourceOrderPageState();
}

class _SourceOrderPageState extends State<SourceOrderPage> {
  late final _draft = [...widget.providers];
  bool _saving = false;
  String? _error;
  Future<void> _sortBySpeed() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSortBySpeed!();
      final providers = await SourinApi.listProviders();
      if (!mounted) return;
      setState(() {
        _draft
          ..clear()
          ..addAll(managedSourceList(providers));
      });
      // The delegated sort reports a successful save itself. It may also
      // return without writing when there are no measurements to sort by.
    } catch (e) {
      if (mounted) setState(() => _error = userErrorText(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _move(int from, int to) {
    if (_saving ||
        from < 0 ||
        from >= _draft.length ||
        to < 0 ||
        to >= _draft.length ||
        from == to) {
      return;
    }
    setState(() => _draft.insert(to, _draft.removeAt(from)));
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await SourinApi.setProviderOrder(_draft.map((p) => p.id).toList());
      widget.onSaved();
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = userErrorText(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => SettingsSubPage(
    title: '源排序',
    subtitle: '拖动或使用箭头调整首页与搜索的源顺序，每项均显示来源',
    pinnedHeader: Padding(
      padding: const EdgeInsets.only(bottom: Sp.x3),
      child: Row(
        children: [
          ui.FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '正在保存…' : '保存顺序'),
          ),
          if (widget.onSortBySpeed != null) ...[
            const SizedBox(width: Sp.x3),
            ui.TextButton(
              onPressed: _saving ? null : _sortBySpeed,
              child: const Text('按速度排序'),
            ),
          ],
          if (_error != null)
            Expanded(
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
    ),
    scrollBody: ReorderableListView.builder(
      padding: EdgeInsets.only(bottom: Sp.bottomBarInset),
      buildDefaultDragHandles: false,
      itemCount: _draft.length,
      onReorder: (oldIndex, newIndex) {
        _move(oldIndex, newIndex > oldIndex ? newIndex - 1 : newIndex);
      },
      itemBuilder: (context, index) {
        final provider = _draft[index];
        final origin = widget.origins
            .where(
              (o) =>
                  o.providerIds.contains(provider.id) ||
                  o.relatedProviderIds.contains(provider.id),
            )
            .firstOrNull;
        return Padding(
          key: ValueKey(provider.id),
          padding: const EdgeInsets.only(bottom: Sp.x3),
          child: miuix.MiuixCard(
            child: ui.ListTile(
              title: _managedSourceTitle(provider),
              subtitle: ValueListenableBuilder<DiscoverySnapshot?>(
                valueListenable: SourceDiscoveryService.current,
                builder: (context, snapshot, _) {
                  final discovered = _installedDiscoverySource(
                    snapshot,
                    provider.id,
                  );
                  final label = sourceOriginDescription(
                    origin,
                    provider,
                    origins: widget.origins,
                    installedFromDiscovery: discovered != null,
                  );
                  return Text([
                    label,
                    if (discovered != null) _githubOriginDescription(discovered),
                    if (!provider.enabled) '已关闭',
                  ].join(' · '));
                },
              ),
              leading: Text('${index + 1}'),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ui.IconButton(
                    key: ValueKey('source-order-up-${provider.id}'),
                    tooltip: '上移',
                    onPressed: _saving || index == 0
                        ? null
                        : () => _move(index, index - 1),
                    icon: const Icon(Icons.keyboard_arrow_up),
                  ),
                  ui.IconButton(
                    key: ValueKey('source-order-down-${provider.id}'),
                    tooltip: '下移',
                    onPressed: _saving || index == _draft.length - 1
                        ? null
                        : () => _move(index, index + 1),
                    icon: const Icon(Icons.keyboard_arrow_down),
                  ),
                  ReorderableDragStartListener(
                    key: ValueKey('source-order-drag-${provider.id}'),
                    index: index,
                    enabled: !_saving,
                    child: const ui.Tooltip(
                      message: '拖动排序',
                      child: Padding(
                        padding: EdgeInsets.all(Sp.x3),
                        child: Icon(Icons.drag_handle),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );
}

/// 统一打开非 JS/HTTP 源（TVBox / M3U 直播 / 内置源）的在线编辑或个性化覆盖规则弹窗
Future<bool> openManagedSourceConfigEditor(
  BuildContext context, {
  required ProviderManifest provider,
  SourceOrigin? origin,
}) async {
  if (isDemoProvider(provider.id)) return false;
  ProviderRawConfig? raw;
  try {
    raw = await SourinApi.getProviderRawConfig(provider.id);
  } catch (e) {
    if (context.mounted) showAppToast(context, userErrorText(e));
    return false;
  }
  if (!context.mounted) return false;
  if (raw == null || (!raw.isTvbox && !raw.isM3uLive)) {
    final saved = await showAppDialog<bool>(
      context: context,
      builder: (_) => OverrideEditorDialog(
        targetId: provider.id,
        sourceName: sourceDisplayLabel(provider.name, providerId: provider.id),
      ),
    );
    return saved == true;
  }
  SourceOrigin? resolvedOrigin = origin;
  if (raw.isM3uLive && (resolvedOrigin == null || resolvedOrigin.kind != 'live')) {
    try {
      final catalog = await SourinApi.sourceCatalogGet();
      resolvedOrigin = catalog.origins
          .where((o) => o.kind == 'live' && o.providerIds.contains(provider.id))
          .firstOrNull;
    } catch (_) {}
  }
  if (!context.mounted) return false;
  final saved = await showAppDialog<bool>(
    context: context,
    builder: (_) => SourceConfigEditDialog(
      provider: provider,
      rawConfig: raw!,
      liveOrigin: resolvedOrigin?.kind == 'live' ? resolvedOrigin : null,
    ),
  );
  return saved == true;
}

/// 清爽统一的「编辑源」弹窗（支持 TVBox 点播源与 M3U 直播源在线编辑）
class SourceConfigEditDialog extends StatefulWidget {
  const SourceConfigEditDialog({
    super.key,
    required this.provider,
    required this.rawConfig,
    this.liveOrigin,
  });

  final ProviderManifest provider;
  final ProviderRawConfig rawConfig;
  final SourceOrigin? liveOrigin;

  @override
  State<SourceConfigEditDialog> createState() => _SourceConfigEditDialogState();
}

class _SourceConfigEditDialogState extends State<SourceConfigEditDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.rawConfig.name.isNotEmpty
        ? widget.rawConfig.name
        : widget.provider.name,
  );
  late final TextEditingController _api = TextEditingController(
    text: widget.rawConfig.isTvbox
        ? widget.rawConfig.api
        : widget.rawConfig.url,
  );
  late final TextEditingController _ext = TextEditingController(
    text: widget.rawConfig.ext ?? '',
  );
  late final TextEditingController _backups = TextEditingController(
    text: widget.liveOrigin?.backupUrls.join('\n') ?? '',
  );
  late bool _searchable = widget.rawConfig.searchable;
  bool _saving = false;
  String? _error;

  bool get _isTvbox => widget.rawConfig.isTvbox;

  @override
  void dispose() {
    _name.dispose();
    _api.dispose();
    _ext.dispose();
    _backups.dispose();
    super.dispose();
  }

  Future<void> _openOverrides() async {
    if (_saving) return;
    await showAppDialog<bool>(
      context: context,
      builder: (_) => OverrideEditorDialog(
        targetId: widget.provider.id,
        sourceName: sourceDisplayLabel(
          widget.provider.name,
          providerId: widget.provider.id,
        ),
      ),
    );
  }

  Future<void> _save() async {
    if (_saving) return;
    final name = _name.text.trim();
    final endpoint = _api.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '请填写显示名称');
      return;
    }
    if (endpoint.isEmpty) {
      setState(() => _error = _isTvbox ? '请填写接口地址或 CSP 标识' : '请填写直播订阅地址');
      return;
    }
    final backups = _isTvbox ? const <String>[] : sourceBackupUrls(_backups.text);
    if (backups.length > 8) {
      setState(() => _error = '备用地址最多 8 个');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (_isTvbox) {
        await SourinApi.updateProviderConfig(
          id: widget.provider.id,
          name: name,
          api: endpoint,
          ext: _ext.text.trim(),
          searchable: _searchable,
        );
      } else {
        final updated = await SourinApi.updateProviderConfig(
          id: widget.provider.id,
          name: name,
          url: endpoint,
        );
        final liveOrigin = widget.liveOrigin;
        if (liveOrigin != null) {
          await SourinApi.sourceCatalogSetOrigin(
            liveOrigin.id,
            name: name,
            primaryUrl: endpoint,
            backupUrls: backups,
          );
        } else if (backups.isNotEmpty) {
          final catalog = await SourinApi.sourceCatalogGet();
          final created = catalog.origins
              .where((o) => o.kind == 'live' && o.providerIds.contains(updated.id))
              .firstOrNull;
          if (created != null) {
            await SourinApi.sourceCatalogSetOrigin(
              created.id,
              name: name,
              primaryUrl: endpoint,
              backupUrls: backups,
            );
          }
        }
      }
      if (!mounted) return;
      showAppToast(context, '已保存「$name」配置', style: okToastStyle());
      Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = userErrorText(e);
        });
      }
    }
  }

  Widget _fieldLabel(String label, {String? hint}) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: FontSizes.sm,
              fontWeight: FontWeight.w600,
              color: colors.onSurface,
            ),
          ),
          if (hint != null) ...[
            const SizedBox(width: Sp.x2),
            Expanded(
              child: Text(
                hint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final displayTitle = sourceDisplayLabel(
      widget.provider.name,
      providerId: widget.provider.id,
    );
    return AppDialogShell(
      key: ValueKey('source-edit-dialog-${widget.provider.id}'),
      title: '编辑源 · $displayTitle',
      subtitle: _isTvbox
          ? 'TVBox 站点参数 · 保存后保留既有启用状态与排序位置'
          : 'M3U 直播源配置 · 保存后保留既有启用状态与排序位置',
      width: 520,
      fill: false,
      closeEnabled: !_saving,
      onClose: () => Navigator.of(context).pop(false),
      actions: Row(
        children: [
          if (_isTvbox)
            ui.TextButton(
              key: const ValueKey('source-edit-open-override'),
              onPressed: _saving ? null : _openOverrides,
              child: const Text('高级：个性化覆盖规则'),
            ),
          const Spacer(),
          ui.TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          const SizedBox(width: Sp.x2),
          ui.FilledButton(
            key: const ValueKey('source-edit-save'),
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '正在保存…' : '保存'),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _fieldLabel(_isTvbox ? '显示名称' : '直播源名称'),
          ui.TextField(
            key: const ValueKey('source-edit-name'),
            controller: _name,
            enabled: !_saving,
            semanticLabel: '显示名称',
            decoration: InputDecoration(
              hintText: _isTvbox ? '输入站点显示名称' : '输入直播列表名称',
            ),
          ),
          const SizedBox(height: Sp.x3),
          _fieldLabel(
            _isTvbox ? '接口地址 / CSP 标识' : '直播订阅地址',
            hint: _isTvbox ? '支持 CMS HTTP(S) 接口或 csp_ 类名' : '支持 HTTP / HTTPS 播放列表',
          ),
          ui.TextField(
            key: ValueKey(_isTvbox ? 'source-edit-api' : 'source-edit-url'),
            controller: _api,
            enabled: !_saving,
            semanticLabel: _isTvbox ? '接口地址' : '直播订阅地址',
            decoration: InputDecoration(
              hintText: _isTvbox
                  ? 'https://example.com/api.php/provide/vod 或 csp_Xxx'
                  : 'https://example.com/live.m3u',
            ),
          ),
          if (_isTvbox) ...[
            const SizedBox(height: Sp.x3),
            _fieldLabel('扩展参数 (ext)', hint: '可选 JSON 或站点自定义参数，留空清除'),
            ui.TextField(
              key: const ValueKey('source-edit-ext'),
              controller: _ext,
              enabled: !_saving,
              minLines: 3,
              maxLines: 5,
              semanticLabel: '扩展参数',
              decoration: const InputDecoration(
                hintText: '例如 {"site":["https://..."]} 或自定义扩展文本',
              ),
            ),
            const SizedBox(height: Sp.x3),
            DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surfaceContainerHighest.withValues(alpha: 0.38),
                borderRadius: BorderRadius.circular(Radii.xs),
                border: Border.all(
                  color: colors.outlineVariant.withValues(alpha: 0.65),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Sp.x3,
                  vertical: Sp.x2,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '允许参与聚合搜索',
                            style: TextStyle(
                              fontSize: FontSizes.sm,
                              fontWeight: FontWeight.w500,
                              color: colors.onSurface,
                            ),
                          ),
                          Text(
                            '关闭后仅用于分类浏览，不响应全局搜索扇出',
                            style: TextStyle(
                              fontSize: FontSizes.cap,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    ui.Switch(
                      key: const ValueKey('source-edit-searchable'),
                      value: _searchable,
                      onChanged: _saving
                          ? null
                          : (v) => setState(() => _searchable = v),
                    ),
                  ],
                ),
              ),
            ),
          ] else ...[
            const SizedBox(height: Sp.x3),
            _fieldLabel('备用地址（可选）', hint: '每行一个 HTTP/HTTPS 地址，主地址失败时按序回退'),
            ui.TextField(
              key: const ValueKey('source-edit-backups'),
              controller: _backups,
              enabled: !_saving,
              minLines: 2,
              maxLines: 4,
              semanticLabel: '备用地址',
              decoration: const InputDecoration(
                hintText: 'https://backup.example.com/live.m3u',
              ),
            ),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: Sp.x3),
              child: Text(
                _error!,
                key: const ValueKey('source-edit-error'),
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.error,
                ),
              ),
            ),
        ],
      ),
    );
  }
}


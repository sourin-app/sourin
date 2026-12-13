import 'dart:async';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';

import '../../core/ffi.dart' show SourinCoreException, userErrorText;
import '../../core/home_failure_retry.dart';
import '../../core/source_discovery.dart';
import '../../core/source_health.dart';
import '../../core/sourin_api.dart';
import '../tokens.dart';
import '../widgets/app_dialog_shell.dart';
import '../widgets/app_menu.dart';
import '../widgets/miuix_controls.dart' as ui;
import '../widgets/overlay_motion.dart';
import '../widgets/plugin_speedtest.dart';
import '../widgets/plugin_edit_dialog.dart';
import '../widgets/settings_dropdown.dart';
import '../widgets/settings_sub_page.dart';
import '../widgets/reorderable_card_grid.dart' show ReorderableCardGrid;
import '../widgets/source_bar.dart' show sourceDisplayLabel;
import '../widgets/source_address_fields.dart';
import '../widgets/source_pan_badge.dart';
import '../widgets/tvbox_source_panel.dart';
import 'source_discovery_page.dart';
import '../widgets/push_link_dialog.dart';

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
            !'${p.name} ${p.id}'.toLowerCase().contains(needle))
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
  final parents = origins.where(
    (o) =>
        isTvboxSubscriptionOrigin(o) &&
        o.relatedProviderIds.contains(provider.id),
  );
  if (parents.isNotEmpty) {
    final names = parents
        .map((o) => o.name.trim().isEmpty ? 'TVBox 订阅' : o.name.trim())
        .toSet();
    return '来自 ${names.join('、')}';
  }
  if (origin != null && isTvboxSubscriptionOrigin(origin)) {
    final name = origin.name.trim();
    return '来自 ${name.isEmpty ? 'TVBox 订阅' : name}';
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
  final name = sourceDisplayLabel(provider.name);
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
  String _query = '';
  final _searchController = TextEditingController();
  String? _originId;
  bool _subscriptionsExpanded = false;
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
      setState(() {
        _providers = results[0] as List<ProviderManifest>;
        _catalog = results[1] as SourceCatalog;
        final origins = <String, SourceOrigin>{};
        final groups = <String, SourceOriginGroup>{};
        for (final origin in _catalog!.origins) {
          for (final id in origin.providerIds) {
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
      name: origin.name.trim().isEmpty ? 'TVBox 订阅' : origin.name,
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

  Widget _subscriptionRow(SourceOrigin origin) => Padding(
            key: ValueKey('subscription-overview-${origin.id}'),
            padding: const EdgeInsets.only(bottom: Sp.x2),
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: Sp.x2,
              runSpacing: Sp.x1,
              children: [
                ui.TextButton(
                  onPressed: () => setState(() => _originId = origin.id),
                  child: Text('${origin.name.trim().isEmpty ? 'TVBox 订阅' : origin.name} · ${origin.providerIds.length} 个子源'),
                ),
                ui.TextButton(
                  key: ValueKey('subscription-edit-${origin.id}'),
                  onPressed: _busy ? null : () => _editOrigin(origin),
                  child: const Text('编辑地址'),
                ),
                ui.TextButton(
                  key: ValueKey('subscription-update-${origin.id}'),
                  onPressed: _busy ? null : () => _updateOrigin(origin),
                  child: const Text('订阅更新'),
                ),
              ],
            ),
          );

  Widget _filters() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Wrap(
        spacing: Sp.x2,
        runSpacing: Sp.x2,
        children: [
          for (final type in ManagedSourceType.values)
            ui.ChoiceChip(
              key: ValueKey('source-type-${type.name}'),
              label: Text(type.label),
              selected: _type == type,
              onSelected: (_) => setState(() => _type = type),
            ),
          SearchableSourceOriginPicker(
            origins: _catalog?.origins ?? const [],
            selected: _originId,
            onSelected: (id) => setState(() => _originId = id),
          ),
          SizedBox(
            width: 180,
            child: Row(
              children: [
                const Text('状态：'),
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
        ],
      ),
      if (_selectedOrigin case final origin?) ...[
        const SizedBox(height: Sp.x3),
        Wrap(
          key: const ValueKey('source-origin-summary'),
          spacing: Sp.x2,
          runSpacing: Sp.x2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              '${origin.name.trim().isEmpty ? 'TVBox 订阅' : origin.name} · ${({...origin.providerIds, ...origin.relatedProviderIds}).length} 个源',
            ),
            ui.TextButton(
              key: const ValueKey('source-origin-edit'),
              onPressed: _busy ? null : () => _editOrigin(origin),
              child: const Text('编辑地址'),
            ),
            ui.TextButton(
              key: const ValueKey('source-origin-update'),
              onPressed: _busy ? null : () => _updateOrigin(origin),
              child: const Text('订阅更新'),
            ),
            _originUpdateStatus(origin),
          ],
        ),
      ],
      const SizedBox(height: Sp.x3),
      ui.TextField(
        key: const ValueKey('source-manager-search'),
        controller: _searchController,
        semanticLabel: '搜索源名称',
        onChanged: (value) => setState(() => _query = value),
        decoration: const InputDecoration(
          hintText: '搜索源名称',
          prefixIcon: Icon(Icons.search),
        ),
      ),
      const SizedBox(height: Sp.x3),
      Wrap(
        spacing: Sp.x2,
        runSpacing: Sp.x2,
        children: [
          ui.FilledButton.icon(
            onPressed: _busy ? null : () => _run(widget.onImportTvbox),
            icon: const Icon(Icons.add),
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
          ui.OutlinedButton(
            onPressed: _busy ? null : _openOrder,
            child: const Text('调整顺序'),
          ),
          AppMenuButton<String>(
            tooltip: '更多操作',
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
              if (value == 'auto-update' &&
                  widget.subscriptionSettings != null) {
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
                AppMenuItem(value: 'health', label: '健康检测', enabled: !_busy),
              if (widget.onReload != null)
                AppMenuItem(value: 'reload', label: '重新加载 JS', enabled: !_busy),
              if (widget.subscriptionSettings != null)
                const AppMenuItem(value: 'auto-update', label: '订阅自动更新'),
              if (widget.onPanShare != null)
                const AppMenuItem(value: 'pan', label: '识别网盘链接'),
              const AppMenuItem(value: 'push-link', label: '打开推送链接'),
              if (defaultTargetPlatform == TargetPlatform.windows)
                AppMenuItem(value: 'local-directory', label: '添加本机目录', enabled: !_busy),
              const AppMenuItem(value: 'paste', label: '粘贴 JS 源码'),
              const AppMenuItem(value: 'discover', label: 'GitHub 源发现'),
            ],
          ),
          PluginSpeedTestAllButton(
            pluginIds: managedSourceList(_providers)
                .where((p) => p.enabled && p.capabilities.vod)
                .map((p) => p.id)
                .toList(),
            onFinished: widget.onSpeedTestFinished,
          ),
        ],
      ),
      const SizedBox(height: Sp.x3),
    ],
  );

  Future<void> _showRequestDetails(
    ProviderManifest provider,
  ) => showAppDialog<void>(
    context: context,
    builder: (dialogContext) => AppDialogShell(
      title: '${provider.name} · 请求记录',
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

  Widget _sourceHealth(ProviderManifest provider) => ListenableBuilder(
    listenable: SourceHealthStore.instance,
    builder: (context, _) {
      final snapshot = SourceHealthStore.instance.snapshot(provider.id);
      final failure = snapshot.latestFailure;
      final checked = snapshot.lastCheckedAt;
      final color = failure == null
          ? Theme.of(context).colorScheme.onSurfaceVariant
          : Theme.of(context).colorScheme.error;
      final text = failure != null
          ? '${failure.operation.label} · ${tvboxShortTime(failure.checkedAt.millisecondsSinceEpoch ~/ 1000)}\n${failure.failure?.safeSummary ?? '本次请求未完成'}'
          : checked == null
          ? SourceHealthStore.instance.projectionStale(provider.id)
              ? '配置已变更，等待列表刷新'
              : '暂无请求记录'
          : '最近请求已完成 · ${tvboxShortTime(checked.millisecondsSinceEpoch ~/ 1000)}';
      return Padding(
        key: ValueKey('source-last-request-${provider.id}'),
        padding: const EdgeInsets.only(top: Sp.x2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              text,
              style: TextStyle(fontSize: FontSizes.cap, color: color),
            ),
            if (checked != null)
              ui.TextButton(
                onPressed: () => _showRequestDetails(provider),
                child: const Text('请求详情'),
              ),
          ],
        ),
      );
    },
  );

  Widget _sourceRow(ProviderManifest provider, {bool stretch = false}) {
    final origin = _originOf(provider.id);
    final group = _groupOf(provider.id);
    final followsSubscription =
        (origin != null && isTvboxSubscriptionOrigin(origin)) ||
        (_catalog?.origins.any(
              (parent) =>
                  isTvboxSubscriptionOrigin(parent) &&
                  parent.relatedProviderIds.contains(provider.id),
            ) ??
            false);
    return Padding(
      key: ValueKey('managed-source-row-${provider.id}'),
      padding: const EdgeInsets.only(bottom: Sp.x3),
      child: miuix.MiuixCard(
        key: ValueKey('managed-source-${provider.id}'),
        child: Padding(
          padding: const EdgeInsets.all(Sp.x3),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: _managedSourceTitle(
                      provider,
                      style: const TextStyle(
                        fontSize: FontSizes.base,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: Sp.x2),
                  Semantics(
                    container: true,
                    label: '启用 ${sourceDisplayLabel(provider.name)}',
                    child: ui.Switch(
                      key: ValueKey('source-enabled-${provider.id}'),
                      value: provider.enabled,
                      onChanged: _busy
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
                  AppMenuButton<String>(
                    tooltip: '源操作',
                    items: const [AppMenuItem(value: 'remove', label: '移除源')],
                    onSelected: (_) => unawaited(
                      _run(() => widget.onRemoveProvider(provider)),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Sp.x1),
              ValueListenableBuilder<DiscoverySnapshot?>(
                valueListenable: SourceDiscoveryService.current,
                builder: (context, snapshot, _) {
                  final discovered = _installedDiscoverySource(
                    snapshot,
                    provider.id,
                  );
                  final status = provider.enabled ? '已启用' : '已停用';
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
                        style: TextStyle(
                          fontSize: FontSizes.sm,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                      if (followsSubscription)
                        Text(
                          '随聚合源更新',
                          key: ValueKey(
                            'source-follows-subscription-${provider.id}',
                          ),
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            color: Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      if (discovered != null)
                        Text(
                          _githubOriginDescription(discovered),
                          key: ValueKey('source-github-origin-${provider.id}'),
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ),
                    ],
                  );
                },
              ),
              if (!provider.working && provider.brokenReason != null)
                Text(
                  provider.brokenReason!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (origin != null) _originUpdateStatus(origin),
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
                    padding: const EdgeInsets.only(top: Sp.x2),
                    child: Text(result.message,
                      style: const TextStyle(fontSize: FontSizes.cap)),
                  );
                },
              ),
              if (stretch) const Spacer(),
              Wrap(
                spacing: Sp.x2,
                runSpacing: Sp.x1,
                children: [
                  ui.OutlinedButton(
                    key: ValueKey('source-configure-${provider.id}'),
                    onPressed: _busy
                        ? null
                        : () async {
                            await widget.onConfigureProvider(provider);
                            if (mounted) await _load();
                          },
                    child: const Text('配置'),
                  ),
                  if (widget.onRetryHomeFailures != null && provider.capabilities.vod)
                    ui.TextButton(
                      key: ValueKey('source-retry-home-${provider.id}'),
                      onPressed: _busy || _retryingHomeSource != null
                          ? null
                          : () => _retryHomeFailures(provider),
                      child: Text(_retryingHomeSource == provider.id
                          ? '正在重试首页失败项…'
                          : '重试首页失败项'),
                    ),
                  if (origin != null && isTvboxSubscriptionOrigin(origin))
                    ui.TextButton(
                      onPressed: _busy ? null : () => _updateOrigin(origin),
                      child: const Text('更新聚合源'),
                    ),
                  if (origin != null)
                    ui.TextButton(
                      onPressed: _busy ? null : () => _editOrigin(origin),
                      child: Text(
                        origin.backupUrls.isEmpty
                            ? '主地址与备用地址'
                            : '地址 · ${origin.backupUrls.length} 个备用',
                      ),
                    ),
                  if (group != null)
                    ui.TextButton(
                      onPressed: _busy ? null : () => _selectProviders(group),
                      child: Text(
                        '提供方 ${group.selectedProviderIds.length}/${group.providerIds.length}',
                      ),
                    ),
                  if (provider.kind == 'js' || provider.kind == 'http')
                    ui.TextButton(
                      onPressed: _busy
                          ? null
                          : () => _run(() => widget.onEditProvider(provider)),
                      child: Text(provider.kind == 'js' ? '编辑 JS' : '编辑 HTTP'),
                    ),
                ],
              ),
            ],
          ),
        ),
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
    final subscriptions = _originId == null && _query.trim().isEmpty
        ? (_catalog?.origins ?? <SourceOrigin>[]).where(isTvboxSubscriptionOrigin).toList()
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
          final rows = (visible.length + columns - 1) ~/ columns;
          final rowIndices = <Key, int>{
            if (hasSubscriptionDisclosure)
              const ValueKey('source-subscriptions-disclosure'): filterCount,
            for (var index = 0; index < shownSubscriptions.length; index++)
              ValueKey('subscription-overview-${shownSubscriptions[index].id}'):
                  subscriptionStart + index,
            for (var index = 0; index < visible.length; index += columns)
              ValueKey('managed-source-row-${visible[index].id}'):
                  index ~/ columns + rowStart,
          };
          return ListView.builder(
            key: const PageStorageKey('source-manager-list'),
            padding: EdgeInsets.only(bottom: Sp.bottomBarInset),
            itemCount: rows + rowStart,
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
                final first = (index - rowStart) * columns;
                if (columns == 1) return _sourceRow(visible[first]);
                return IntrinsicHeight(
                  key: ValueKey('managed-source-row-${visible[first].id}'),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var column = 0; column < columns; column++) ...[
                        if (column > 0) const SizedBox(width: Sp.x3),
                        Expanded(
                          child: first + column < visible.length
                              ? _sourceRow(visible[first + column], stretch: true)
                              : const SizedBox.shrink(),
                        ),
                      ],
                    ],
                  ),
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
      final name = subscriptions
          .where((o) => o.id == selected)
          .firstOrNull
          ?.name;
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
                name ?? '全部聚合来源',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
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
    final matches = widget.origins
        .where(
          (o) => '${o.name} ${o.kind}'.toLowerCase().contains(
            _query.toLowerCase(),
          ),
        )
        .toList();
    return SizedBox(
      width: 280,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ui.TextField(
            autofocus: true,
            onChanged: (value) => setState(() => _query = value),
            decoration: const InputDecoration(hintText: '搜索聚合来源'),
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
                    for (final origin in matches)
                      ui.ListTile(
                        key: ValueKey('source-origin-option-${origin.id}'),
                        title: Text(origin.name),
                        subtitle: Text(
                          '${origin.kind.toUpperCase()} · ${({...origin.providerIds, ...origin.relatedProviderIds}).length} 个源',
                        ),
                        trailing: origin.id == widget.selected
                            ? const Icon(Icons.check)
                            : null,
                        onTap: () => Navigator.of(context).pop(origin.id),
                      ),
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
    final title =
        widget.origins
            .where((origin) => origin.providerIds.contains(id))
            .firstOrNull
            ?.name ??
        id;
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
            .where((o) => o.providerIds.contains(provider.id))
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

import 'dart:async';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';

import '../../core/ffi.dart' show SourinCoreException, userErrorText;
import '../../core/home_failure_retry.dart';
import '../../core/local_plugin_hot_reload.dart';
import '../../core/plugin_marketplace.dart';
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
import '../widgets/local_plugin_dev_dialog.dart';
import '../widgets/github_plugin_install_dialog.dart';
import '../widgets/source_availability_dialog.dart';
import '../widgets/settings_dropdown.dart';
import '../widgets/settings_sub_page.dart';
import '../widgets/reorderable_card_grid.dart' show ReorderableCardGrid;
import '../widgets/source_bar.dart' show sourceDisplayLabel;
import '../widgets/source_address_fields.dart';
import '../widgets/source_origin_badge.dart';
import '../widgets/override_editor_dialog.dart';
import '../widgets/provider_login_panel.dart'
    show ProviderLoginPanel, SessionState;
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

enum ManagedSourceViewMode {
  flat('平铺列表'),
  grouped('按聚合分组');

  const ManagedSourceViewMode(this.label);
  final String label;
}

const kPanSourceGroupKey = 'pan';
const kLoginRequiredSourceGroupKey = 'login-required';
const kRegularSourceGroupKey = 'regular';

/// 网盘类源/插件：通过 manifest 的 source_type 或 kind 显式声明。
bool isPanManagedSource(ProviderManifest provider) =>
    (provider.sourceType ?? '').trim().toLowerCase() == 'pan' ||
    provider.kind.trim().toLowerCase() == 'pan';

/// 需要登录的源/插件：声明了 `loginRequired`，或可用性探测结果为需登录。
bool isLoginRequiredManagedSource(
  ProviderManifest provider, {
  SourceAvailabilityResult? availability,
}) {
  if (provider.capabilities.loginRequired) return true;
  final effective = availability ?? SourceAvailabilityStore.of(provider.id);
  return effective?.status == SourceAvailabilityStatus.loginRequired;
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
          ManagedSourceType.live => p.capabilities.live && !p.isStandaloneDanmaku,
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
    _ => (!provider.isStandaloneDanmaku && provider.capabilities.live)
        ? (remote ? '直播订阅' : '本地直播')
        : '内置源',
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
  return ui.Tooltip(
    message: name,
    child: Text(name, maxLines: 2, overflow: TextOverflow.ellipsis, style: style),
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
  final void Function(int ok, int total)? onSpeedTestFinished;
  final Widget? activity;
  final Widget? subscriptionSettings;

  @override
  State<SourceManagerPage> createState() => _SourceManagerPageState();
}

class _SourceManagerPageState extends State<SourceManagerPage> {
  static const _inlineSubscriptionLimit = 3;

  List<ProviderManifest> _providers = const [];
  Map<String, String> _pluginSources = const {};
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
  int _sessionEpoch = 0;
  Map<String, _SourceSessionInfo> _sessionsByProvider = const {};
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
    ProviderLoginPanel.sessionRevision.addListener(_onSessionRevisionChanged);
    LocalPluginHotReloadService.instance.reloadRevision.addListener(
      _onLocalHotReloadRevisionChanged,
    );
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
    ProviderLoginPanel.sessionRevision.removeListener(_onSessionRevisionChanged);
    LocalPluginHotReloadService.instance.reloadRevision.removeListener(
      _onLocalHotReloadRevisionChanged,
    );
    _searchController.dispose();
    super.dispose();
  }

  void _onLocalHotReloadRevisionChanged() {
    if (!mounted) return;
    unawaited(_load());
  }

  void _onSessionRevisionChanged() {
    if (!mounted) return;
    unawaited(_refreshSessions(_providers));
  }

  Future<void> _refreshSessions(List<ProviderManifest> providers) async {
    final epoch = ++_sessionEpoch;
    final targets = providers
        .where(
          (p) =>
              !isDemoProvider(p.id) &&
              !isCatalogOnlyProvider(p) &&
              p.capabilities.showLoginEntry,
        )
        .toList(growable: false);
    if (targets.isEmpty) {
      if (mounted && epoch == _sessionEpoch && _sessionsByProvider.isNotEmpty) {
        setState(() => _sessionsByProvider = const {});
      }
      return;
    }
    final entries = await Future.wait<MapEntry<String, _SourceSessionInfo>?>(
      targets.map((provider) async {
        final stateWire = await SourinApi.providerSessionStateWire(
          provider.id,
        ).catchError((_) => null);
        if (stateWire == null) return null;
        final state = SessionState.parse(stateWire);
        final session = await SourinApi.providerSession(
          provider.id,
        ).catchError((_) => null);
        final hasSession = session != null && session.isNotEmpty;
        final rawName = session?['display_name'];
        final displayName = rawName is String && rawName.trim().isNotEmpty
            ? rawName.trim()
            : null;
        return MapEntry(
          provider.id,
          _SourceSessionInfo(
            state: state,
            hasSession: hasSession,
            displayName: displayName,
          ),
        );
      }),
    );
    if (!mounted || epoch != _sessionEpoch) return;
    final next = <String, _SourceSessionInfo>{};
    for (final entry in entries) {
      if (entry != null) {
        next[entry.key] = entry.value;
      }
    }
    setState(() => _sessionsByProvider = next);
  }

  Future<void> _load() async {
    final epoch = ++_loadEpoch;
    try {
      final results = await Future.wait<Object>([
        SourinApi.listProviders(),
        SourinApi.sourceCatalogGet(),
        // 来源读取失败不影响管理本机源，但不允许沿用上一次的更新权限。
        SourinApi.listPluginSources().catchError((_) => <String, String>{}),
      ]);
      if (!mounted || epoch != _loadEpoch) return;
      final providers = results[0] as List<ProviderManifest>;
      final catalog = results[1] as SourceCatalog;
      SourceOriginRegistry.syncCatalog(catalog);
      setState(() {
        _providers = providers;
        _pluginSources = results[2] as Map<String, String>;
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
      unawaited(_refreshSessions(providers));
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

  List<ProviderManifest> _providersForOrigin(SourceOrigin origin) =>
      managedSourceList(_providers, origin: origin);

  Future<void> _batchSetProvidersEnabled(
    List<ProviderManifest> providers,
    bool enable, {
    required String scopeLabel,
  }) async {
    if (_busy) return;
    final candidates = <ProviderManifest>[];
    var skipped = 0;
    for (final provider in providers) {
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
                ? '$scopeLabel没有可启用的源（已跳过 $skipped 个不可用或只读源）'
                : '$scopeLabel源均已启用')
            : '$scopeLabel没有已启用的源',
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
      '$scopeLabel已$verb $changed 个源',
      if (enable && skipped > 0) '跳过 $skipped 个不可用或只读源',
      if (failed > 0) '$failed 个失败',
    ];
    showAppToast(
      context,
      parts.join('，'),
      style: failed == 0 && changed > 0 ? okToastStyle() : null,
    );
  }

  Future<void> _batchSetGroupEnabled(
    _ManagedSourceGroup group,
    bool enable,
  ) =>
      _batchSetProvidersEnabled(
        group.providers,
        enable,
        scopeLabel: '该分组',
      );

  Future<void> _batchSetOriginEnabled(
    SourceOrigin origin,
    bool enable,
  ) =>
      _batchSetProvidersEnabled(
        _providersForOrigin(origin),
        enable,
        scopeLabel: formatOriginShortName(origin),
      );

  Set<String> _aggregateMemberIds() {
    final subscriptions = (_catalog?.origins ?? const <SourceOrigin>[])
        .where(isTvboxSubscriptionOrigin);
    final ids = <String>{};
    for (final origin in subscriptions) {
      ids.addAll(origin.providerIds);
      ids.addAll(origin.relatedProviderIds);
    }
    return ids;
  }

  List<_ManagedSourceGroup> _buildAggregateSubgroups(
    String parentKey,
    List<ProviderManifest> members,
  ) {
    final pan = members.where(isPanManagedSource).toList(growable: false);
    final loginRequired = members
        .where((p) => !isPanManagedSource(p) && isLoginRequiredManagedSource(p))
        .toList(growable: false);
    final regular = members
        .where((p) => !isPanManagedSource(p) && !isLoginRequiredManagedSource(p))
        .toList(growable: false);
    if (pan.isEmpty && loginRequired.isEmpty) {
      return const <_ManagedSourceGroup>[];
    }
    return <_ManagedSourceGroup>[
      if (pan.isNotEmpty)
        _ManagedSourceGroup(
          groupKey: '$parentKey:$kPanSourceGroupKey',
          title: '网盘',
          hostLabel: '聚合源内网盘插件与存储源',
          origin: null,
          badgeInfo: null,
          providers: pan,
          isSubgroup: true,
        ),
      if (loginRequired.isNotEmpty)
        _ManagedSourceGroup(
          groupKey: '$parentKey:$kLoginRequiredSourceGroupKey',
          title: '需要登录',
          hostLabel: '聚合源内需要账号登录后使用',
          origin: null,
          badgeInfo: null,
          providers: loginRequired,
          isSubgroup: true,
        ),
      if (regular.isNotEmpty)
        _ManagedSourceGroup(
          groupKey: '$parentKey:$kRegularSourceGroupKey',
          title: '免登录源',
          hostLabel: '聚合源内无需账号即可使用',
          origin: null,
          badgeInfo: null,
          providers: regular,
          isSubgroup: true,
        ),
    ];
  }

  _ManagedSourceGroup _buildPanGroup(
    List<ProviderManifest> providers,
  ) => _ManagedSourceGroup(
    groupKey: kPanSourceGroupKey,
    title: '网盘',
    hostLabel: '网盘类插件与存储源',
    origin: null,
    badgeInfo: null,
    providers: providers,
  );

  _ManagedSourceGroup _buildLoginRequiredGroup(
    List<ProviderManifest> providers,
  ) => _ManagedSourceGroup(
    groupKey: kLoginRequiredSourceGroupKey,
    title: '需要登录',
    hostLabel: '以下源需要账号登录后使用',
    origin: null,
    badgeInfo: null,
    providers: providers,
  );

  _ManagedSourceGroup _buildRegularGroup(List<ProviderManifest> providers) =>
      _ManagedSourceGroup(
        groupKey: kRegularSourceGroupKey,
        title: '免登录源',
        hostLabel: '无需账号即可使用',
        origin: null,
        badgeInfo: null,
        providers: providers,
      );

  List<_ManagedSourceGroup> _buildOriginSubscriptionGroups(
    List<ProviderManifest> visible,
  ) {
    final subscriptions = (_catalog?.origins ?? const <SourceOrigin>[])
        .where(isTvboxSubscriptionOrigin)
        .toList(growable: false);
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
      final host = Uri.tryParse(origin.primaryUrl.trim())?.host ?? '';
      final groupKey = 'origin:${origin.id}';
      groups.add(
        _ManagedSourceGroup(
          groupKey: groupKey,
          title: formatOriginShortName(origin),
          hostLabel: host,
          origin: origin,
          badgeInfo: badgeInfoForOrigin(origin),
          providers: members,
          subgroups: _buildAggregateSubgroups(groupKey, members),
        ),
      );
    }
    return groups;
  }

  List<_ManagedSourceGroup> _buildFlatGroups(List<ProviderManifest> visible) {
    final aggregateIds = _aggregateMemberIds();
    final standalone = visible
        .where((p) => !aggregateIds.contains(p.id))
        .toList(growable: false);
    final pan = standalone.where(isPanManagedSource).toList(growable: false);
    final loginRequired = standalone
        .where((p) => !isPanManagedSource(p) && isLoginRequiredManagedSource(p))
        .toList(growable: false);
    final regular = standalone
        .where((p) => !isPanManagedSource(p) && !isLoginRequiredManagedSource(p))
        .toList(growable: false);
    return <_ManagedSourceGroup>[
      if (pan.isNotEmpty) _buildPanGroup(pan),
      if (loginRequired.isNotEmpty) _buildLoginRequiredGroup(loginRequired),
      if (regular.isNotEmpty) _buildRegularGroup(regular),
      ..._buildOriginSubscriptionGroups(visible),
    ];
  }

  List<_ManagedSourceGroup> _buildSourceGroups(List<ProviderManifest> visible) {
    final aggregateIds = _aggregateMemberIds();
    final standaloneAll = visible
        .where((p) => !aggregateIds.contains(p.id))
        .toList(growable: false);
    final pan = standaloneAll.where(isPanManagedSource).toList(growable: false);
    final loginRequired = standaloneAll
        .where((p) => !isPanManagedSource(p) && isLoginRequiredManagedSource(p))
        .toList(growable: false);
    final standaloneRegular = standaloneAll
        .where((p) => !isPanManagedSource(p) && !isLoginRequiredManagedSource(p))
        .toList(growable: false);
    return <_ManagedSourceGroup>[
      if (pan.isNotEmpty) _buildPanGroup(pan),
      if (loginRequired.isNotEmpty) _buildLoginRequiredGroup(loginRequired),
      if (standaloneRegular.isNotEmpty)
        _ManagedSourceGroup(
          groupKey: 'standalone',
          title: '免登录源',
          hostLabel: '独立 / 内置源 · 无需账号即可使用',
          origin: null,
          badgeInfo: null,
          providers: standaloneRegular,
        ),
      ..._buildOriginSubscriptionGroups(visible),
    ];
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

  Future<void> _checkPluginUpdate(ProviderManifest provider, String source) async {
    if (_busy || _loading || isDemoProvider(provider.id) || provider.kind != 'js') return;
    final epoch = _loadEpoch;
    setState(() => _busy = true);
    var failure = '无法检测插件更新，请稍后重试';
    try {
      final info = await SourinApi.checkPluginUpdate(provider.id);
      if (!mounted || epoch != _loadEpoch || ModalRoute.of(context)?.isCurrent == false) return;
      final remote = info.remoteVersion;
      if (!info.checked || info.id != provider.id || info.sourceUrl != source ||
          remote == null || remote.isEmpty || info.version != provider.version) {
        showAppToast(context, '未能核对插件来源或版本，请刷新后重试');
        return;
      }
      if (!info.hasUpdate || !isNewerPluginVersion(remote, info.version)) {
        showAppToast(context, '没有可用的插件更新');
        return;
      }
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (ctx) => AppDialogShell(
          title: '更新插件',
          subtitle: provider.name,
          onClose: () => Navigator.of(ctx).pop(false),
          actions: Wrap(spacing: Sp.x2, children: [
            ui.TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            ui.FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('确认更新'),
            ),
          ]),
          child: Text(
            '${pluginVersionLabel(info.version)} → ${pluginVersionLabel(remote)}\n'
            '从 ${pluginSourceLabel(source)} 更新，保留已有配置和登录状态。',
          ),
        ),
      );
      if (!mounted || confirmed != true || epoch != _loadEpoch) return;
      failure = '插件未能更新，请刷新后重试';
      final result = await SourinApi.updatePluginFromSource(
        provider.id,
        expectedSourceUrl: source,
        expectedVersion: remote,
      );
      if (!mounted) return;
      if (!result.updated) {
        showAppToast(context, '插件内容未变化');
        return;
      }
      showAppToast(context, '插件已更新到 ${pluginVersionLabel(result.version.isEmpty ? remote : result.version)}');
      widget.onSourcesChanged();
      await _load();
    } catch (_) {
      if (mounted && epoch == _loadEpoch) showAppToast(context, failure);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _installGithub() async {
    final changed = await showGithubPluginInstallDialog(context);
    if (!mounted || changed != true) return;
    widget.onSourcesChanged();
    await _load();
  }

  Future<void> _openLocalPluginDev() async {
    final changed = await showLocalPluginDevDialog(
      context,
      onSourcesChanged: () {
        widget.onSourcesChanged();
        unawaited(_load());
      },
    );
    if (!mounted || !changed) return;
    widget.onSourcesChanged();
    await _load();
  }

  Future<void> _installJs() async {
    var openLocalDev = false;
    final result = await showPluginEditDialog(
      context: context,
      onOpenLocalDev: () {
        openLocalDev = true;
      },
    );
    if (!mounted) return;
    if (openLocalDev) {
      await _openLocalPluginDev();
      return;
    }
    if (result == null) return;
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
    final members = _providersForOrigin(origin);
    final enabledCount = members.where((p) => p.enabled).length;
    final hasDisabledMember =
        members.any((p) => !p.enabled && !isDemoProvider(p.id));
    final hasEnabledMember = enabledCount > 0;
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
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(
                spacing: Sp.x2,
                runSpacing: Sp.x1,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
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
                        child: Wrap(
                          spacing: Sp.x2,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            ui.TextButton(
                              onPressed: () =>
                                  setState(() => _originId = origin.id),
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
                            if (members.isNotEmpty)
                              Text(
                                '已启用 $enabledCount/${members.length}',
                                key: ValueKey(
                                  'subscription-enabled-count-${origin.id}',
                                ),
                                style: TextStyle(
                                  fontSize: FontSizes.cap,
                                  color: enabledCount == 0
                                      ? colors.outline
                                      : colors.onSurfaceVariant,
                                  letterSpacing: 0,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: Sp.x1,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ui.TextButton(
                        key: ValueKey('subscription-enable-${origin.id}'),
                        onPressed: (_busy || !hasDisabledMember)
                            ? null
                            : () => _batchSetOriginEnabled(origin, true),
                        child: const Text('全部启用'),
                      ),
                      ui.TextButton(
                        key: ValueKey('subscription-disable-${origin.id}'),
                        onPressed: (_busy || !hasEnabledMember)
                            ? null
                            : () => _batchSetOriginEnabled(origin, false),
                        child: const Text('全部停用'),
                      ),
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
              _originInlineStatus(origin, keySuffix: origin.id),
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
        key: const ValueKey('source-manager-github-install'),
        onPressed: _busy ? null : _installGithub,
        child: const Text('扩展市场'),
      ),
      ui.OutlinedButton(
        onPressed: _busy ? null : _importLive,
        child: const Text('添加直播'),
      ),
    ],
  );

  Widget _buildToolbarMoreMenu() => AppMenuButton<String>(
    key: const ValueKey('source-manager-more'),
    tooltip: '更多操作',
    icon: AppIcons.more_horiz,
    iconSize: 16,
    compact: true,
    buttonSize: 32,
    outlined: true,
    onSelected: (value) {
      if (value == 'local-js-dev') unawaited(_openLocalPluginDev());
      if (value == 'local-directory') unawaited(_importLocalDirectory());
      if (value == 'github-install') unawaited(_installGithub());
      if (value == 'paste') unawaited(_run(widget.onPasteJs));
      if (value == 'health' && widget.onHealthCheck != null) {
        unawaited(_run(widget.onHealthCheck!));
      }
      if (value == 'reload' && widget.onReload != null) {
        unawaited(_run(widget.onReload!));
      }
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
      const AppMenuItem(
        value: 'push-link',
        label: '打开推送链接',
        icon: AppIcons.link,
      ),
      AppMenuItem(
        value: 'local-js-dev',
        label: '本地 JS / 热重载',
        icon: AppIcons.folder_open_outlined,
        enabled: !_busy,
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
      AppMenuItem(
        value: 'github-install',
        label: '扩展市场',
        icon: AppIcons.link,
        enabled: !_busy,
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
                !p.isStandaloneDanmaku &&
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
                            onPressed: _busy ? null : _installGithub,
                            child: const Text('扩展市场'),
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
                            onPressed: _busy ? null : _installGithub,
                            child: const Text('扩展市场'),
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
          Builder(
            builder: (context) {
              final members = _providersForOrigin(origin);
              final enabledCount = members.where((p) => p.enabled).length;
              final hasDisabledMember =
                  members.any((p) => !p.enabled && !isDemoProvider(p.id));
              final hasEnabledMember = enabledCount > 0;
              return DecoratedBox(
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
                          Wrap(
                            spacing: Sp.x2,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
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
                              if (members.isNotEmpty)
                                Text(
                                  '已启用 $enabledCount/${members.length}',
                                  key: const ValueKey('source-origin-enabled-count'),
                                  style: TextStyle(
                                    fontSize: FontSizes.cap,
                                    color: enabledCount == 0
                                        ? colors.outline
                                        : colors.onSurfaceVariant,
                                    letterSpacing: 0,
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
                            key: const ValueKey('source-origin-enable-all'),
                            onPressed: (_busy || !hasDisabledMember)
                                ? null
                                : () => _batchSetOriginEnabled(origin, true),
                            child: const Text('全部启用'),
                          ),
                          ui.TextButton(
                            key: const ValueKey('source-origin-disable-all'),
                            onPressed: (_busy || !hasEnabledMember)
                                ? null
                                : () => _batchSetOriginEnabled(origin, false),
                            child: const Text('全部停用'),
                          ),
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
              );
            },
          ),
        ],
        ValueListenableBuilder<LocalPluginHotReloadState>(
          valueListenable: LocalPluginHotReloadService.instance.state,
          builder: (context, hotState, _) {
            if (!hotState.isActive) return const SizedBox.shrink();
            return Padding(
              padding: const EdgeInsets.only(top: Sp.x2),
              child: _buildHotReloadBanner(colors, hotState),
            );
          },
        ),
        const SizedBox(height: Sp.x2),
      ],
    );
  }

  Widget _buildHotReloadBanner(
    ColorScheme colors,
    LocalPluginHotReloadState hotState,
  ) {
    final summary = hotState.syncing
        ? '正在同步本地插件…'
        : hotState.lastError != null
        ? '同步异常：${hotState.lastError}'
        : hotState.lastResult != null
        ? hotState.lastResult!.summaryText
        : '监听中（递归扫描 .js，${hotState.syncDeletes ? '同步删除已开启' : '同步删除已关闭'}）';
    return DecoratedBox(
      key: const ValueKey('local-plugin-hot-reload-banner'),
      decoration: BoxDecoration(
        color: colors.primaryContainer.withValues(alpha: 0.32),
        borderRadius: BorderRadius.circular(Radii.xs),
        border: Border.all(
          color: colors.primary.withValues(alpha: 0.35),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Sp.x3, vertical: Sp.x2),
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
                      AppIcons.refresh,
                      size: 15,
                      color: colors.primary,
                    ),
                    const SizedBox(width: Sp.x1),
                    Flexible(
                      child: Text(
                        '本地开发热重载：${hotState.watchDirectory}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeights.semibold,
                          color: colors.onSurface,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  summary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: hotState.lastError != null
                        ? colors.error
                        : colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            Wrap(
              spacing: Sp.x1,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                ui.TextButton(
                  key: const ValueKey('hot-reload-banner-sync'),
                  onPressed: hotState.syncing
                      ? null
                      : () => unawaited(
                          LocalPluginHotReloadService.instance
                              .syncNow(reason: 'banner'),
                        ),
                  child: const Text('立即同步'),
                ),
                ui.TextButton(
                  key: const ValueKey('hot-reload-banner-manage'),
                  onPressed: _openLocalPluginDev,
                  child: const Text('管理'),
                ),
                ui.TextButton(
                  key: const ValueKey('hot-reload-banner-stop'),
                  onPressed: () => unawaited(
                    LocalPluginHotReloadService.instance.stopWatching(),
                  ),
                  child: const Text('停止'),
                ),
              ],
            ),
          ],
        ),
      ),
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
    builder: (dialogContext) => ListenableBuilder(
      listenable: SourceHealthStore.instance,
      builder: (context, _) {
        final records = SourceHealthStore.instance
            .snapshot(provider.id)
            .requests;
        return AppDialogShell(
          title: '${sourceDisplayLabel(provider.name, providerId: provider.id)} · 请求记录',
          subtitle: '按操作显示最近结果，不代表整个源不可用',
          fill: false,
          onClose: () => Navigator.of(dialogContext).pop(),
          actions: records.isEmpty
              ? null
              : ui.TextButton(
                  key: ValueKey('source-clear-health-${provider.id}'),
                  onPressed: () {
                    SourceHealthStore.instance.clearProvider(provider.id);
                  },
                  child: const Text('清除记录'),
                ),
          child: records.isEmpty
              ? Text(
                  '暂无请求记录',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                )
              : Column(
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
                ),
        );
      },
    ),
  );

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
      final failure = snapshot.activeFailure;
      final checked = snapshot.lastCheckedAt;
      final colors = Theme.of(context).colorScheme;
      final staleFailure =
          failure != null && SourceHealthStore.instance.isFailureStale(failure);
      final color = (failure == null || staleFailure)
          ? colors.onSurfaceVariant
          : colors.error;
      final text = failure != null
          ? '${failure.operation.label}${staleFailure ? '（较早）' : ''} · ${tvboxShortTime(failure.checkedAt.millisecondsSinceEpoch ~/ 1000)}\n${failure.failure?.safeSummary ?? '本次请求未完成'}'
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
        final sessionInfo = isDemo || isCatalogOnly
            ? null
            : _sessionsByProvider[provider.id];
        final isLoggedIn = sessionInfo?.isLoggedIn ?? false;
        final isExpiredSession = sessionInfo?.isExpiredSession ?? false;
        final isPan = isPanManagedSource(provider);
        final isStandaloneDanmaku = provider.isStandaloneDanmaku;
        final isShortDrama = provider.isShortDrama;
        final suppressStaleLoginRequiredAvailability =
            isLoggedIn &&
            availability?.status == SourceAvailabilityStatus.loginRequired;
        final availabilityChip = suppressStaleLoginRequiredAvailability
            ? null
            : _availabilityBadgeFor(provider.id, availability);
        final showDeclaredLoginChip =
            !isDemo &&
            !isCatalogOnly &&
            !isLoggedIn &&
            !isExpiredSession &&
            provider.capabilities.loginRequired &&
            availability?.status != SourceAvailabilityStatus.loginRequired;
        final showVersion = !isDemo && provider.kind == 'js' && provider.version.trim().isNotEmpty;
        final hasAny =
            showVersion ||
            isDemo ||
            isCatalogOnly ||
            isPan ||
            isStandaloneDanmaku ||
            isShortDrama ||
            isLoggedIn ||
            isExpiredSession ||
            showDeclaredLoginChip ||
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
              if (showVersion)
                _SourceMetaChip(
                  key: ValueKey('source-version-${provider.id}'),
                  label: pluginVersionLabel(provider.version),
                  tone: _SourceMetaTone.neutral,
                ),
              if (isDemo)
                _SourceMetaChip(
                  key: ValueKey('source-demo-badge-${provider.id}'),
                  label: '示例 · 仅查看',
                  tone: _SourceMetaTone.neutral,
                ),
              if (isCatalogOnly)
                _SourceMetaChip(
                  key: ValueKey('source-catalog-badge-${provider.id}'),
                  label: '仅信息源 · 无播放',
                  tone: _SourceMetaTone.info,
                ),
              if (isPan)
                _SourceMetaChip(
                  key: ValueKey('source-pan-type-badge-${provider.id}'),
                  label: '网盘',
                  tone: _SourceMetaTone.info,
                ),
              if (isStandaloneDanmaku)
                _SourceMetaChip(
                  key: ValueKey('source-danmaku-type-badge-${provider.id}'),
                  label: '弹幕源',
                  tone: _SourceMetaTone.info,
                ),
              if (isShortDrama)
                _SourceMetaChip(
                  key: ValueKey('source-short-drama-type-badge-${provider.id}'),
                  label: '短剧',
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
              if (isLoggedIn)
                _SourceMetaChip(
                  key: ValueKey('source-logged-in-badge-${provider.id}'),
                  label: '已登录',
                  tone: _SourceMetaTone.success,
                )
              else if (isExpiredSession)
                _SourceMetaChip(
                  key: ValueKey('source-session-expired-badge-${provider.id}'),
                  label: '登录已失效',
                  tone: _SourceMetaTone.danger,
                )
              else if (showDeclaredLoginChip)
                _SourceMetaChip(
                  key: ValueKey('source-login-required-badge-${provider.id}'),
                  label: '需登录',
                  tone: _SourceMetaTone.warning,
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
    final icon = provider.isStandaloneDanmaku
        ? AppIcons.subtitles_outlined
        : provider.isShortDrama
            ? AppIcons.play_circle_outline
            : switch (provider.kind) {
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
    final plugin = !isDemo && provider.kind == 'js';
    final source = plugin ? _pluginSources[provider.id]?.trim() : null;
    final description = plugin ? provider.description?.trim() ?? '' : '';
    final isCatalogOnly = isCatalogOnlyProvider(provider);
    final sessionInfo = isDemo || isCatalogOnly
        ? null
        : _sessionsByProvider[provider.id];
    final accountName = (sessionInfo?.isLoggedIn ?? false)
        ? (sessionInfo?.displayName ?? '')
        : '';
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
              if (accountName.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: Sp.x1),
                  child: Row(
                    children: [
                      Icon(
                        AppIcons.person_outline,
                        size: 13,
                        color: colors.primary,
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          '账号：$accountName',
                          key: ValueKey('source-account-${provider.id}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            fontWeight: FontWeight.w500,
                            color: colors.primary,
                            letterSpacing: 0,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (description.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: Sp.x1),
                  child: Text(
                    description,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: FontSizes.cap, color: colors.onSurfaceVariant),
                  ),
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
                      !provider.isStandaloneDanmaku &&
                          provider.capabilities.live &&
                          provider.kind != 'm3u_live'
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
                          '仅提供视频信息与榜单目录（不提供播放），点击影片后自动匹配可用播放源',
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
                              if (source != null && source.isNotEmpty)
                                ui.TextButton(
                                  key: ValueKey('source-plugin-update-${provider.id}'),
                                  onPressed: _busy ? null : () => _checkPluginUpdate(provider, source),
                                  child: const Text('检测更新'),
                                ),
                              if (hasSubscriptionUpdate)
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
    final isPanGroup =
        group.groupKey == kPanSourceGroupKey ||
        group.groupKey.endsWith(':$kPanSourceGroupKey');
    final isLoginGroup =
        group.groupKey == kLoginRequiredSourceGroupKey ||
        group.groupKey.endsWith(':$kLoginRequiredSourceGroupKey');
    return Padding(
      key: ValueKey('source-group-header-${group.groupKey}'),
      padding: EdgeInsets.only(
        left: group.isSubgroup ? Sp.x4 : 0,
        top: group.isSubgroup ? Sp.x1 : Sp.x2,
        bottom: group.isSubgroup ? Sp.x1 : Sp.x2,
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surfaceContainerHighest.withValues(
            alpha: group.isSubgroup ? 0.25 : 0.45,
          ),
          borderRadius: BorderRadius.circular(Radii.xs),
          border: Border.all(
            color: colors.outlineVariant.withValues(
              alpha: group.isSubgroup ? 0.7 : 1.0,
            ),
          ),
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: Sp.x3,
            vertical: group.isSubgroup ? Sp.x1 : Sp.x2,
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
                              size: group.isSubgroup ? 18 : 20,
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
                                isPanGroup
                                    ? AppIcons.cloud_outlined
                                    : isLoginGroup
                                    ? AppIcons.lock_outline
                                    : AppIcons.folder_outlined,
                                size: group.isSubgroup ? 15 : 16,
                                color: isPanGroup || isLoginGroup
                                    ? colors.primary
                                    : colors.onSurfaceVariant,
                              ),
                            Text(
                              group.title,
                              style: TextStyle(
                                fontSize: group.isSubgroup
                                    ? FontSizes.sm
                                    : FontSizes.base,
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
      scrollBody: ValueListenableBuilder<int>(
        valueListenable: SourceAvailabilityStore.revision,
        builder: (context, _, _) => LayoutBuilder(
        builder: (context, constraints) {
          final columns = ReorderableCardGrid.columnsFor(constraints.maxWidth);
          final flatGroups = groupedMode
              ? const <_ManagedSourceGroup>[]
              : _buildFlatGroups(visible);
          final useStructuredEntries =
              groupedMode ||
              flatGroups.length > 1 ||
              (flatGroups.length == 1 &&
                  flatGroups.single.groupKey != kRegularSourceGroupKey);
          final groupedEntries = <_GroupedListEntry>[];
          void appendGroup(_ManagedSourceGroup group) {
            groupedEntries.add(_GroupedHeaderEntry(group));
            if (_collapsedGroupKeys.contains(group.groupKey)) return;
            if (group.subgroups.isNotEmpty) {
              for (final subgroup in group.subgroups) {
                appendGroup(subgroup);
              }
              return;
            }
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
          if (groupedMode) {
            for (final group in _buildSourceGroups(visible)) {
              appendGroup(group);
            }
          } else if (useStructuredEntries) {
            for (final group in flatGroups) {
              appendGroup(group);
            }
          }
          final contentRows = useStructuredEntries
              ? groupedEntries.length
              : (visible.length + columns - 1) ~/ columns;
          final rowIndices = <Key, int>{
            if (hasSubscriptionDisclosure)
              const ValueKey('source-subscriptions-disclosure'): filterCount,
            for (var index = 0; index < shownSubscriptions.length; index++)
              ValueKey('subscription-overview-${shownSubscriptions[index].id}'):
                  subscriptionStart + index,
            if (useStructuredEntries)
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
                if (useStructuredEntries) {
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
    this.isSubgroup = false,
    this.subgroups = const <_ManagedSourceGroup>[],
  });

  final String groupKey;
  final String title;
  final String hostLabel;
  final SourceOrigin? origin;
  final SourceOriginBadgeInfo? badgeInfo;
  final List<ProviderManifest> providers;
  final bool isSubgroup;
  final List<_ManagedSourceGroup> subgroups;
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

class _SourceSessionInfo {
  const _SourceSessionInfo({
    required this.state,
    required this.hasSession,
    this.displayName,
  });

  final SessionState state;
  final bool hasSession;
  final String? displayName;

  bool get isLoggedIn =>
      hasSession &&
      (state == SessionState.active || state == SessionState.expiring);

  bool get isExpiredSession => hasSession && state == SessionState.expired;
}


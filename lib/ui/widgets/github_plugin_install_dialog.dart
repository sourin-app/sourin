import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/plugin_marketplace.dart';
import '../../core/sourin_api.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import 'app_dialog_shell.dart';
import 'app_toast.dart';
import 'marketplace_sheets.dart';
import 'miuix_controls.dart' as ui;
import 'overlay_motion.dart';

Future<bool?> showGithubPluginInstallDialog(
  BuildContext context, {
  Set<String> missingCsp = const {},
}) => showAppDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (_) => GithubPluginInstallDialog(missingCsp: missingCsp),
);

class GithubPluginInstallDialog extends StatefulWidget {
  const GithubPluginInstallDialog({super.key, this.missingCsp = const {}});
  final Set<String> missingCsp;

  @override
  State<GithubPluginInstallDialog> createState() =>
      _GithubPluginInstallState();
}

enum _Category {
  all('全部'),
  pan('网盘'),
  csp('CSP 能力'),
  login('需登录'),
  general('通用源');

  const _Category(this.label);
  final String label;

  bool matches(GithubPluginEntry entry) => switch (this) {
    all => true,
    pan => entry.type.toLowerCase() == 'pan',
    csp => entry.csp.isNotEmpty,
    login => entry.loginRequired == true,
    general =>
      entry.type.toLowerCase() != 'pan' &&
          entry.csp.isEmpty &&
          entry.loginRequired != true,
  };
}

enum _PluginStatusFilter {
  all('全部状态'),
  installable('未安装'),
  updatable('可更新'),
  installed('已安装');

  const _PluginStatusFilter(this.label);
  final String label;
}

enum _ImportStatusFilter {
  all('全部状态'),
  available('未导入'),
  imported('已导入');

  const _ImportStatusFilter(this.label);
  final String label;
}

enum _Section {
  plugins('插件'),
  sources('聚合源'),
  lives('直播源'),
  linked('推荐分仓'),
  search('GitHub 发现');

  const _Section(this.label);
  final String label;
}

String _normalizeMarketUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme) {
    return trimmed.replaceFirst(RegExp(r'/+$'), '');
  }
  final normalized = uri.replace(
    scheme: uri.scheme.toLowerCase(),
    host: uri.host.toLowerCase(),
  );
  return normalized.toString().replaceFirst(RegExp(r'/+$'), '');
}

class _GithubPluginInstallState extends State<GithubPluginInstallDialog> {
  final _input = TextEditingController();
  final _inventory = MarketplaceInventory();
  final _installed = <String, PluginInstallResult>{};
  final _chosen = <String>{};
  final _installedSources = <String>{};
  final _installedLives = <String>{};
  final _localSourceUrls = <String>{};
  final _localLiveUrls = <String>{};
  List<PluginRegistry> _registries = const [];
  List<GithubPluginEntry> _entries = const [];
  List<MarketplaceSourceEntry> _sources = const [];
  List<MarketplaceLiveEntry> _lives = const [];
  List<MarketplaceLinkedRegistry> _linked = const [];
  List<PluginRepository> _repos = const [];
  int _page = 0;
  bool _hasMore = false;
  _Section _section = _Section.plugins;
  String? _previewInput;
  String? _registryId;
  _Category _category = _Category.all;
  _PluginStatusFilter _pluginStatus = _PluginStatusFilter.all;
  _ImportStatusFilter _importStatus = _ImportStatusFilter.all;
  bool _batchMode = false;
  late final _missing = {...widget.missingCsp};
  int _request = 0;
  Timer? _debounce;
  bool _loading = false;
  bool _changed = false;
  String? _progress;
  String? _busyItemKey;
  String _mirrorPrefix = '';

  bool get _search => _section == _Section.search;
  bool get _writing => _progress != null || _busyItemKey != null;
  String get _text => _input.text.trim();
  bool get _address => _text.contains('/') || _text.contains('://');
  bool get _direct =>
      _previewInput != null || (_section == _Section.plugins && _address);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _input.dispose();
    super.dispose();
  }

  void _close() {
    if (_writing) return;
    _debounce?.cancel();
    _request++;
    Navigator.of(context).pop(_changed);
  }

  void _reset() {
    _debounce?.cancel();
    _request++;
    _loading = false;
    _chosen.clear();
    _batchMode = false;
    _entries = const [];
    _sources = const [];
    _lives = const [];
    _linked = const [];
    _repos = const [];
    _previewInput = null;
    _category = _Category.all;
    _pluginStatus = _PluginStatusFilter.all;
    _importStatus = _ImportStatusFilter.all;
    _registryId = null;
    _hasMore = false;
    _page = 0;
  }

  void _switchSection(_Section next) {
    if (_writing || next == _section) return;
    final enteringSearch = next == _Section.search;
    final leavingSearch = _section == _Section.search && !enteringSearch;
    if (enteringSearch || leavingSearch) {
      _input.clear();
      setState(() {
        _reset();
        _section = next;
      });
      if (enteringSearch) {
        unawaited(_searchGithub());
      } else {
        unawaited(_load());
      }
      return;
    }
    setState(() {
      _chosen.clear();
      _batchMode = false;
      _importStatus = _ImportStatusFilter.all;
      _section = next;
    });
  }

  void _edit(String value) {
    if (_writing) return;
    final wasDirect = _previewInput != null;
    final reload =
        _section == _Section.plugins &&
        !_address &&
        (wasDirect || (_entries.isEmpty && !_loading));
    setState(() {
      _chosen.clear();
      if (wasDirect || _search || (_section == _Section.plugins && _address)) {
        _reset();
      }
    });
    if (_search && !_address) {
      _debounce = Timer(Motion.slow, _searchGithub);
    } else if (reload) {
      unawaited(_load());
    }
  }

  Future<void> _searchGithub({bool more = false}) async {
    if (_writing || !_search || _address) return;
    _debounce?.cancel();
    final request = ++_request;
    final page = more ? _page + 1 : 1;
    setState(() => _loading = true);
    try {
      final result = await SourinApi.pluginMarketplaceSearchGithub(
        _text.isEmpty ? 'topic:sourin-plugin' : _text,
        page: page,
      );
      if (!mounted || request != _request) return;
      setState(() {
        _repos = [if (more) ..._repos, ...result.items];
        _page = page;
        _hasMore =
            page < 50 &&
            result.items.isNotEmpty &&
            _repos.length < result.totalCount;
      });
    } catch (e) {
      if (!mounted || request != _request) return;
      final limited = RegExp(
        '限流|频繁|限额|上限|rate.limit|429',
        caseSensitive: false,
      ).hasMatch(e.toString());
      showAppToast(
        context,
        limited ? 'GitHub 搜索次数已达上限，请稍后再试' : '未能搜索 GitHub，请稍后再试',
      );
    } finally {
      if (mounted && request == _request) setState(() => _loading = false);
    }
  }

  Future<void> _syncAuxiliaryState(int request) async {
    try {
      final mirror = await SourinApi.pluginMarketplaceMirrorGet();
      if (mounted && request == _request) {
        setState(() => _mirrorPrefix = mirror.trim());
      }
    } catch (_) {}
    try {
      final catalog = await SourinApi.sourceCatalogGet();
      if (!mounted || request != _request) return;
      final srcUrls = <String>{};
      final liveUrls = <String>{};
      for (final origin in catalog.origins) {
        final urls = <String>[
          origin.primaryUrl,
          if (origin.lastSuccessfulUrl != null) origin.lastSuccessfulUrl!,
          ...origin.backupUrls,
        ].map(_normalizeMarketUrl).where((u) => u.isNotEmpty);
        final kind = origin.kind.trim().toLowerCase();
        if (kind == 'm3u_live' || kind == 'live') {
          liveUrls.addAll(urls);
        } else if (kind == 'tvbox' || kind == 'aggregator') {
          srcUrls.addAll(urls);
        } else {
          srcUrls.addAll(urls);
          liveUrls.addAll(urls);
        }
      }
      setState(() {
        _localSourceUrls
          ..clear()
          ..addAll(srcUrls);
        _localLiveUrls
          ..clear()
          ..addAll(liveUrls);
      });
    } catch (_) {}
  }

  Future<void> _load({String? preview, bool refresh = false}) async {
    if (_writing) return;
    _debounce?.cancel();
    final request = ++_request;
    setState(() {
      _loading = true;
      _previewInput = preview;
      _entries = const [];
      _sources = const [];
      _lives = const [];
      _linked = const [];
      _chosen.clear();
      if (preview != null) {
        _category = _Category.all;
        _pluginStatus = _PluginStatusFilter.all;
        _registryId = null;
        _section = _Section.plugins;
      }
    });
    var failure = preview == null
        ? '无法读取市场源，请刷新重试'
        : '无法读取插件，请检查仓库或链接后重试';
    try {
      final List<GithubPluginEntry> rows;
      List<MarketplaceSourceEntry> sourceRows = const [];
      List<MarketplaceLiveEntry> liveRows = const [];
      List<MarketplaceLinkedRegistry> linkedRows = const [];
      if (preview == null) {
        final sources = await SourinApi.pluginRegistriesList();
        if (!mounted || request != _request) return;
        setState(() {
          _registries = sources;
          if (!sources.any((s) => s.id == _registryId && s.enabled)) {
            _registryId = null;
          }
        });
        final enabled = {
          for (final s in sources)
            if (s.enabled) s.id,
        };
        PluginMarketplaceIndex index;
        try {
          index = await SourinApi.pluginMarketplaceIndex(refresh: refresh);
        } catch (_) {
          if (enabled.isEmpty) return;
          rethrow;
        }
        if (!mounted || request != _request) return;
        rows = index.plugins
            .where((e) => e.community || enabled.contains(e.registryId))
            .toList();
        sourceRows = index.sources
            .where((e) => e.community || enabled.contains(e.registryId))
            .toList();
        liveRows = index.lives
            .where((e) => e.community || enabled.contains(e.registryId))
            .toList();
        linkedRows = index.registries;
        if (index.failures.isNotEmpty) {
          final names = index.failures.take(3).map((f) => f.name).join('、');
          showAppToast(context, '${index.failures.length} 个市场源未能读取：$names');
        }
      } else {
        rows = await SourinApi.listGithubRepoPlugins(preview);
        if (!mounted || request != _request) return;
        if (rows.isEmpty) showAppToast(context, '没有找到可安装的插件');
      }
      if (rows.isEmpty &&
          sourceRows.isEmpty &&
          liveRows.isEmpty &&
          linkedRows.isEmpty) {
        unawaited(_syncAuxiliaryState(request));
        return;
      }
      failure = '无法核对已安装插件，请稍后重试';
      final (local, pluginSources) = await (
        SourinApi.listPlugins(),
        SourinApi.listPluginSources(),
      ).wait;
      if (!mounted || request != _request) return;
      setState(() {
        _inventory.sync(local, pluginSources, rows);
        _installed.forEach(_inventory.installed);
        _entries = rows;
        _sources = sourceRows;
        _lives = liveRows;
        _linked = linkedRows;
        if (preview != null) {
          final available = _visible.where((e) => _inventory.status(e).install);
          if (available.length == 1) {
            _chosen.add(available.single.url);
            _batchMode = true;
          }
        }
      });
      unawaited(_syncAuxiliaryState(request));
    } catch (_) {
      if (mounted && request == _request) showAppToast(context, failure);
    } finally {
      if (mounted && request == _request) setState(() => _loading = false);
    }
  }

  void _preview(String repo) {
    if (_writing || repo.isEmpty) return;
    FocusScope.of(context).unfocus();
    if (_input.text != repo) _input.text = repo;
    unawaited(_load(preview: repo));
  }

  Future<bool> _manage(Future<void> Function() save) async {
    if (_writing) return false;
    _debounce?.cancel();
    _request++;
    setState(() {
      _loading = false;
      _progress = '保存中…';
    });
    try {
      await save();
      if (!mounted) return false;
      _progress = null;
      _input.clear();
      setState(() {
        _reset();
        _section = _Section.plugins;
      });
      await _load();
      return true;
    } catch (_) {
      if (!mounted) return false;
      setState(() => _progress = null);
      showAppToast(context, '未能保存市场源，请检查仓库或链接后重试');
      return false;
    }
  }

  Future<List<PluginRegistry>?> _openPrivateRegistryDialog() async {
    if (_writing) return null;
    final submitted = await showAppDialog<PrivateRegistryFormResult>(
      context: context,
      builder: (_) => const PrivateRegistryDialog(),
    );
    if (!mounted || submitted == null) return null;
    if (submitted.input.isEmpty || submitted.token.isEmpty) {
      showAppToast(context, '请填写私有源地址和访问凭据');
      return null;
    }
    final ok = await _manage(
      () => SourinApi.pluginRegistriesAdd(
        submitted.input,
        name: submitted.name.isEmpty ? null : submitted.name,
        private: true,
        authKind: submitted.authKind,
        token: submitted.token,
        username: submitted.authKind == 'webdav_basic'
            ? submitted.username
            : null,
      ),
    );
    return ok ? _registries : null;
  }

  Future<String?> _openMirrorSettingsDialog() async {
    if (_writing) return null;
    String current = _mirrorPrefix;
    try {
      current = await SourinApi.pluginMarketplaceMirrorGet();
    } catch (_) {}
    if (!mounted) return null;
    _mirrorPrefix = current;
    final next = await showAppDialog<String>(
      context: context,
      builder: (_) => MirrorSettingsDialog(initialValue: current),
    );
    if (!mounted || next == null) return null;
    try {
      final applied = await SourinApi.pluginMarketplaceMirrorSet(next);
      if (!mounted) return null;
      setState(() => _mirrorPrefix = applied.trim());
      showAppToast(
        context,
        applied.isEmpty ? '已恢复直连模式' : '已保存公开源加速镜像',
      );
      unawaited(_load(refresh: true));
      return _mirrorPrefix;
    } catch (_) {
      if (mounted) {
        showAppToast(context, '加速镜像地址无效，请填写不含查询参数的公开 HTTPS 地址');
      }
      return null;
    }
  }

  Future<List<PluginRegistry>?> _remove(PluginRegistry source) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AppDialogShell(
        title: '移除市场源',
        onClose: () => Navigator.of(ctx).pop(false),
        actions: Wrap(
          spacing: Sp.x2,
          children: [
            ui.TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            ui.FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('确认移除'),
            ),
          ],
        ),
        child: Text(
          source.private
              ? '移除私有源「${source.name}」？本机钥匙串里的访问凭据将一并清除，已安装的插件保留。'
              : '移除「${source.name}」？已安装的插件和配置将保留。',
        ),
      ),
    );
    if (mounted && confirmed == true) {
      final ok = await _manage(() => SourinApi.pluginRegistriesRemove(source.id));
      return ok ? _registries : null;
    }
    return null;
  }

  Future<void> _openRegistryManager() async {
    if (_writing) return;
    try {
      final currentMirror = await SourinApi.pluginMarketplaceMirrorGet();
      if (mounted) setState(() => _mirrorPrefix = currentMirror.trim());
    } catch (_) {}
    if (!mounted) return;
    await showAppDialog<void>(
      context: context,
      builder: (_) => MarketplaceRegistryManagerDialog(
        registries: _registries,
        mirrorPrefix: _mirrorPrefix,
        activeRegistryId: _registryId,
        onAddPublic: (input) async {
          final ok = await _manage(() => SourinApi.pluginRegistriesAdd(input));
          return ok ? _registries : null;
        },
        onAddPrivate: _openPrivateRegistryDialog,
        onConfigureMirror: _openMirrorSettingsDialog,
        onToggleEnabled: (source) async {
          final ok = await _manage(
            () => SourinApi.pluginRegistriesSetEnabled(
              source.id,
              !source.enabled,
            ),
          );
          return ok ? _registries : null;
        },
        onRemove: _remove,
        onFilterRegistry: (id) {
          if (!mounted) return;
          setState(() {
            _chosen.clear();
            _registryId = id;
          });
        },
      ),
    );
  }

  bool _isSourceImported(MarketplaceSourceEntry entry) =>
      _installedSources.contains(entry.url) ||
      _localSourceUrls.contains(_normalizeMarketUrl(entry.url));

  bool _isLiveImported(MarketplaceLiveEntry entry) =>
      _installedLives.contains(entry.url) ||
      _localLiveUrls.contains(_normalizeMarketUrl(entry.url));

  int _pluginStatusRank(GithubPluginEntry entry) {
    final s = _inventory.status(entry);
    if (s.update) return 0;
    if (s.install) return 1;
    if (s.label.startsWith('已安装')) return 2;
    if (s.label.startsWith('已在其他仓库')) return 3;
    return 4; // 示例 · 仅查看
  }

  bool _matchesPluginStatus(GithubPluginEntry entry) {
    final s = _inventory.status(entry);
    return switch (_pluginStatus) {
      _PluginStatusFilter.all => true,
      _PluginStatusFilter.installable => s.install,
      _PluginStatusFilter.updatable => s.update,
      _PluginStatusFilter.installed =>
        !s.install && !s.label.startsWith('示例'),
    };
  }

  List<GithubPluginEntry> get _visible {
    if (_address && _previewInput == null) return const [];
    final q = _previewInput != null ? '' : _text.toLowerCase();
    final filtered = _entries.where((e) {
      if (_registryId != null && _registryId != e.registryId) return false;
      if (!_category.matches(e)) return false;
      if (!_matchesPluginStatus(e)) return false;
      if (_missing.isNotEmpty && !e.csp.any(_missing.contains)) return false;
      if (q.startsWith('csp_') || q.startsWith('@csp ')) {
        return e.csp.contains(
          _text.substring(q.startsWith('csp_') ? 4 : 5).trim(),
        );
      }
      return q.isEmpty ||
          [
            e.id,
            e.name,
            e.description,
            e.type,
            e.registryName,
            ...e.csp,
          ].whereType<String>().any((v) => v.toLowerCase().contains(q));
    }).toList();
    // 稳定按状态优先级排序：可更新 → 未安装 → 已安装 → 异源 → 示例
    final indexed = filtered.indexed.toList()
      ..sort((a, b) {
        final rankDiff = _pluginStatusRank(a.$2).compareTo(
          _pluginStatusRank(b.$2),
        );
        return rankDiff != 0 ? rankDiff : a.$1.compareTo(b.$1);
      });
    return [for (final item in indexed) item.$2];
  }

  List<MarketplaceSourceEntry> get _visibleSources {
    final q = _text.toLowerCase();
    final filtered = _sources.where((e) {
      if (_registryId != null && _registryId != e.registryId) return false;
      final imported = _isSourceImported(e);
      if (_importStatus == _ImportStatusFilter.available && imported) {
        return false;
      }
      if (_importStatus == _ImportStatusFilter.imported && !imported) {
        return false;
      }
      return q.isEmpty ||
          [
            e.id,
            e.name,
            e.description,
            e.registryName,
            ...e.requiresPlugins,
            ...e.requiresCsp,
          ].any((v) => v.toLowerCase().contains(q));
    }).toList();
    final indexed = filtered.indexed.toList()
      ..sort((a, b) {
        final diff = (_isSourceImported(a.$2) ? 1 : 0).compareTo(
          _isSourceImported(b.$2) ? 1 : 0,
        );
        return diff != 0 ? diff : a.$1.compareTo(b.$1);
      });
    return [for (final item in indexed) item.$2];
  }

  List<MarketplaceLiveEntry> get _visibleLives {
    final q = _text.toLowerCase();
    final filtered = _lives.where((e) {
      if (_registryId != null && _registryId != e.registryId) return false;
      final imported = _isLiveImported(e);
      if (_importStatus == _ImportStatusFilter.available && imported) {
        return false;
      }
      if (_importStatus == _ImportStatusFilter.imported && !imported) {
        return false;
      }
      return q.isEmpty ||
          [e.id, e.name, e.description, e.registryName]
              .any((v) => v.toLowerCase().contains(q));
    }).toList();
    final indexed = filtered.indexed.toList()
      ..sort((a, b) {
        final diff = (_isLiveImported(a.$2) ? 1 : 0).compareTo(
          _isLiveImported(b.$2) ? 1 : 0,
        );
        return diff != 0 ? diff : a.$1.compareTo(b.$1);
      });
    return [for (final item in indexed) item.$2];
  }

  void _select(GithubPluginEntry entry, bool selected) {
    if (selected) {
      if (entry.id != null) {
        for (final other in _entries.where((e) => e.id == entry.id)) {
          _chosen.remove(other.url);
        }
      }
      _chosen.add(entry.url);
    } else {
      _chosen.remove(entry.url);
    }
  }

  List<GithubPluginEntry> _missingPluginsForSource(
    MarketplaceSourceEntry entry,
  ) {
    final matched = <String, GithubPluginEntry>{};
    for (final reqId in entry.requiresPlugins) {
      final candidate = _entries
          .where((p) => p.id == reqId && _inventory.status(p).install)
          .firstOrNull;
      if (candidate != null) matched[candidate.url] = candidate;
    }
    for (final reqCsp in entry.requiresCsp) {
      final alreadyHas = _entries.any(
        (p) => p.csp.contains(reqCsp) && !_inventory.status(p).install,
      );
      if (alreadyHas) continue;
      final candidate = _entries
          .where((p) => p.csp.contains(reqCsp) && _inventory.status(p).install)
          .firstOrNull;
      if (candidate != null) matched[candidate.url] = candidate;
    }
    return matched.values.toList(growable: false);
  }

  Future<void> _installSinglePlugin(GithubPluginEntry entry) async {
    if (_writing || _loading) return;
    final status = _inventory.status(entry);
    if (!status.install) return;
    setState(() => _busyItemKey = entry.url);
    try {
      final result = await SourinApi.installPlugin(
        entry.url,
        newOnly: true,
        manifestId: entry.id,
        manifestVersion: entry.version,
        sha256: entry.sha256.isEmpty ? null : entry.sha256,
        registryId: entry.private && entry.registryId.isNotEmpty
            ? entry.registryId
            : null,
      );
      if (!mounted) return;
      if (result.id.isEmpty) throw const FormatException();
      setState(() {
        _installed[entry.url] = result;
        _inventory.installed(entry.url, result);
        _chosen.remove(entry.url);
        _changed = true;
        _busyItemKey = null;
      });
      showAppToast(context, '已安装「${entry.name}」');
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyItemKey = null);
      showAppToast(context, '安装失败：${_installFailureHint(e)}');
    }
  }

  Future<void> _updateSinglePlugin(GithubPluginEntry entry) async {
    if (_writing || _loading) return;
    final status = _inventory.status(entry);
    if (!status.update || entry.id == null) return;
    setState(() => _busyItemKey = entry.url);
    try {
      final result = await SourinApi.updatePluginFromSource(
        entry.id!,
        expectedSourceUrl: entry.url,
        expectedVersion: entry.version,
        expectedSha256: entry.sha256.isEmpty ? null : entry.sha256,
        registryId: entry.private && entry.registryId.isNotEmpty
            ? entry.registryId
            : null,
      );
      if (!mounted) return;
      setState(() {
        if (result.updated) {
          _inventory.updated(
            entry.id!,
            result.version.isEmpty ? entry.version : result.version,
          );
          _changed = true;
        }
        _busyItemKey = null;
      });
      showAppToast(
        context,
        result.updated ? '已更新「${entry.name}」' : '插件内容未变化',
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyItemKey = null);
      showAppToast(context, '更新失败：${_installFailureHint(e)}');
    }
  }

  Future<void> _installSource(MarketplaceSourceEntry entry) async {
    if (_writing || _loading) return;
    final needed = _missingPluginsForSource(entry);
    var installDeps = false;
    if (needed.isNotEmpty) {
      final names = needed.map((e) => e.name).join('、');
      final choice = await showAppDialog<String>(
        context: context,
        builder: (ctx) => AppDialogShell(
          title: '检测到配套插件',
          onClose: () => Navigator.of(ctx).pop('cancel'),
          actions: Wrap(
            spacing: Sp.x2,
            children: [
              ui.TextButton(
                onPressed: () => Navigator.of(ctx).pop('only'),
                child: const Text('仅导入源'),
              ),
              ui.FilledButton(
                key: const ValueKey('source-install-with-plugins'),
                onPressed: () => Navigator.of(ctx).pop('both'),
                child: Text('一并安装 ${needed.length} 个插件并导入'),
              ),
            ],
          ),
          child: Text('「${entry.name}」依赖以下市场插件：$names。是否同时安装？'),
        ),
      );
      if (!mounted || choice == null || choice == 'cancel') return;
      installDeps = choice == 'both';
    }
    setState(() {
      _busyItemKey = entry.url;
      _progress = '正在导入「${entry.name}」…';
    });
    try {
      if (installDeps) {
        for (final dep in needed) {
          final res = await SourinApi.installPlugin(
            dep.url,
            newOnly: true,
            manifestId: dep.id,
            manifestVersion: dep.version,
            sha256: dep.sha256.isEmpty ? null : dep.sha256,
            registryId: dep.private && dep.registryId.isNotEmpty
                ? dep.registryId
                : null,
          );
          if (!mounted) return;
          if (res.id.isNotEmpty) {
            _installed[dep.url] = res;
            _inventory.installed(dep.url, res);
          }
        }
      }
      await SourinApi.pluginMarketplaceInstallSource(
        url: entry.url,
        name: entry.name,
        sha256: entry.sha256.isEmpty ? null : entry.sha256,
        registryId: entry.registryId.isEmpty ? null : entry.registryId,
      );
      if (!mounted) return;
      setState(() {
        _installedSources.add(entry.url);
        _localSourceUrls.add(_normalizeMarketUrl(entry.url));
        _changed = true;
        _progress = null;
        _busyItemKey = null;
      });
      showAppToast(
        context,
        installDeps ? '已安装配套插件并导入「${entry.name}」' : '已导入聚合源「${entry.name}」',
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _busyItemKey = null;
      });
      showAppToast(context, '导入失败：${_installFailureHint(e)}');
    }
  }

  Future<void> _installLive(MarketplaceLiveEntry entry) async {
    if (_writing || _loading) return;
    setState(() {
      _busyItemKey = entry.url;
      _progress = '正在导入直播源「${entry.name}」…';
    });
    try {
      await SourinApi.pluginMarketplaceInstallLive(
        url: entry.url,
        name: entry.name,
        sha256: entry.sha256.isEmpty ? null : entry.sha256,
        registryId: entry.registryId.isEmpty ? null : entry.registryId,
      );
      if (!mounted) return;
      setState(() {
        _installedLives.add(entry.url);
        _localLiveUrls.add(_normalizeMarketUrl(entry.url));
        _changed = true;
        _progress = null;
        _busyItemKey = null;
      });
      showAppToast(context, '已导入直播源「${entry.name}」');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _busyItemKey = null;
      });
      showAppToast(context, '导入直播源失败：${_installFailureHint(e)}');
    }
  }

  Future<void> _apply(
    List<GithubPluginEntry> batch, {
    required bool update,
    bool closeOnInstallSuccess = true,
  }) async {
    if (_writing || _loading || batch.isEmpty) return;
    var failed = 0;
    var done = 0;
    String? failReason;
    for (final (index, entry) in batch.indexed) {
      if (!mounted) return;
      setState(
        () =>
            _progress = '${update ? '更新' : '安装'}中 ${index + 1}/${batch.length}',
      );
      try {
        final status = _inventory.status(entry);
        if (update && status.update) {
          final result = await SourinApi.updatePluginFromSource(
            entry.id!,
            expectedSourceUrl: entry.url,
            expectedVersion: entry.version,
            expectedSha256: entry.sha256.isEmpty ? null : entry.sha256,
            registryId: entry.private && entry.registryId.isNotEmpty
                ? entry.registryId
                : null,
          );
          if (!mounted) return;
          if (!result.updated) continue;
          _inventory.updated(
            entry.id!,
            result.version.isEmpty ? entry.version : result.version,
          );
        } else if (!update && status.install) {
          final result = await SourinApi.installPlugin(
            entry.url,
            newOnly: true,
            manifestId: entry.id,
            manifestVersion: entry.version,
            sha256: entry.sha256.isEmpty ? null : entry.sha256,
            registryId: entry.private && entry.registryId.isNotEmpty
                ? entry.registryId
                : null,
          );
          if (!mounted) return;
          if (result.id.isEmpty) throw const FormatException();
          _installed[entry.url] = result;
          _inventory.installed(entry.url, result);
          _chosen.remove(entry.url);
        } else {
          failed++;
          _chosen.remove(entry.url);
          continue;
        }
        _changed = true;
        done++;
      } catch (e) {
        failed++;
        failReason ??= _installFailureHint(e);
      }
    }
    if (!mounted) return;
    setState(() => _progress = null);
    if (update) {
      showAppToast(
        context,
        failed > 0
            ? '已更新 $done 个，$failed 个未更新：${failReason ?? '请刷新后重试'}'
            : done == 0
            ? '插件内容未变化'
            : '已更新 $done 个插件',
      );
    } else if (failed == 0) {
      showAppToast(context, '已安装 $done 个插件');
      if (closeOnInstallSuccess) {
        _close();
      } else {
        setState(() => _batchMode = false);
      }
    } else {
      showAppToast(
        context,
        '已安装 $done 个，$failed 个未安装：${failReason ?? '请检查网络或插件后重试'}',
      );
    }
  }

  String _installFailureHint(Object error) {
    final text = error.toString();
    if (text.contains('sha256')) {
      return '文件完整性校验未通过，已拦截安装';
    }
    if (text.contains('未授权') || text.contains('凭据')) {
      return '私有源授权无效，请检查访问凭据';
    }
    if (text.contains('无法连接插件仓库') ||
        text.contains('无法建立插件下载连接') ||
        text.contains('超时') ||
        RegExp(
          'timeout|reset|connection|network',
          caseSensitive: false,
        ).hasMatch(text)) {
      return '无法连接插件仓库，请检查网络或代理后重试';
    }
    if (text.contains('暂时无法访问插件仓库') ||
        RegExp('rate.limit|429|限流|频繁', caseSensitive: false).hasMatch(text)) {
      return '访问过于频繁，请稍后重试';
    }
    if (text.contains('已存在') ||
        text.contains('同名') ||
        RegExp('conflict|already exists', caseSensitive: false).hasMatch(text)) {
      return '存在同名插件冲突，请检查后重试';
    }
    if (text.contains('语法') ||
        text.contains('未找到插件文件') ||
        text.contains('不是有效的 JS 插件')) {
      return '插件文件无效或不存在，请检查后重试';
    }
    return '请检查网络或插件后重试';
  }

  String _originForPlugin(GithubPluginEntry entry) =>
      entry.registryName.isNotEmpty
      ? entry.registryName
      : _previewInput != null && !_previewInput!.contains('://')
      ? _previewInput!
      : pluginSourceLabel(entry.url);

  Future<void> _openPluginDetail(GithubPluginEntry entry) async {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final status = _inventory.status(entry);
    final visual = marketplaceVisualForPlugin(entry.type, colors, isDark);
    await showAppDialog<void>(
      context: context,
      builder: (_) => MarketplaceDetailDialog(
        title: entry.name,
        visual: visual,
        origin: _originForPlugin(entry),
        url: entry.url,
        version: entry.version,
        description: entry.description,
        statusLabel: status.label,
        isPrivate: entry.private,
        loginRequired: entry.loginRequired == true,
        sha256: entry.sha256,
        verifiedAt: entry.verifiedAt,
        path: entry.path,
        csp: entry.csp,
        primaryActionLabel: status.update
            ? '更新插件'
            : status.install
            ? '安装插件'
            : null,
        onPrimaryAction: status.update
            ? () => unawaited(_updateSinglePlugin(entry))
            : status.install
            ? () => unawaited(_installSinglePlugin(entry))
            : null,
      ),
    );
  }

  Future<void> _openSourceDetail(MarketplaceSourceEntry entry) async {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final imported = _isSourceImported(entry);
    final missingDeps = _missingPluginsForSource(entry);
    await showAppDialog<void>(
      context: context,
      builder: (_) => MarketplaceDetailDialog(
        title: entry.name,
        visual: marketplaceVisualForSource(colors, isDark),
        origin: entry.registryName.isNotEmpty
            ? entry.registryName
            : pluginSourceLabel(entry.url),
        url: entry.url,
        description: entry.description,
        statusLabel: imported ? '已导入' : entry.kind.toUpperCase(),
        isPrivate: entry.private,
        loginRequired: entry.loginRequired == true,
        sha256: entry.sha256,
        verifiedAt: entry.verifiedAt,
        path: entry.path,
        requiresPlugins: entry.requiresPlugins,
        requiresCsp: entry.requiresCsp,
        missingDepNames: missingDeps.map((d) => d.name).toList(growable: false),
        primaryActionLabel: imported ? null : '导入聚合源',
        onPrimaryAction: imported ? null : () => unawaited(_installSource(entry)),
      ),
    );
  }

  Future<void> _openLiveDetail(MarketplaceLiveEntry entry) async {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final imported = _isLiveImported(entry);
    await showAppDialog<void>(
      context: context,
      builder: (_) => MarketplaceDetailDialog(
        title: entry.name,
        visual: marketplaceVisualForLive(colors, isDark),
        origin: entry.registryName.isNotEmpty
            ? entry.registryName
            : pluginSourceLabel(entry.url),
        url: entry.url,
        description: entry.description,
        statusLabel: imported ? '已导入' : entry.kind.toUpperCase(),
        isPrivate: entry.private,
        sha256: entry.sha256,
        verifiedAt: entry.verifiedAt,
        path: entry.path,
        primaryActionLabel: imported ? null : '导入直播源',
        onPrimaryAction: imported ? null : () => unawaited(_installLive(entry)),
      ),
    );
  }

  Widget _chip(
    String label,
    bool selected,
    VoidCallback change, {
    Key? key,
    IconData? icon,
  }) => ui.ChoiceChip(
    key: key,
    label: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Icon(icon, size: 13),
          const SizedBox(width: 4),
        ],
        Flexible(
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ],
    ),
    padding: const EdgeInsets.symmetric(horizontal: Sp.x2 + 2, vertical: Sp.x1),
    selected: selected,
    onSelected: _writing
        ? null
        : (_) => setState(() {
            _chosen.clear();
            change();
          }),
  );

  Widget _statusTag(
    BuildContext context, {
    required String label,
    required Color tint,
    IconData? icon,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: tint.withValues(alpha: isDark ? 0.18 : 0.11),
        borderRadius: Radii.rFull,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: tint),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: tint,
            ),
          ),
        ],
      ),
    );
  }

  Widget _cardShell({
    Key? key,
    required Widget child,
    VoidCallback? onTap,
    bool highlighted = false,
    bool accentBorder = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = highlighted
        ? colors.primary.withValues(alpha: isDark ? 0.14 : 0.07)
        : (isDark
              ? colors.surfaceContainerHigh.withValues(alpha: 0.62)
              : colors.surfaceContainerLow);
    final border = highlighted
        ? colors.primary.withValues(alpha: 0.55)
        : accentBorder
        ? colors.primary.withValues(alpha: isDark ? 0.42 : 0.35)
        : colors.outlineVariant.withValues(alpha: isDark ? 0.45 : 0.65);
    return DecoratedBox(
      key: key,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: border),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: ui.InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(Sp.x3),
            child: child,
          ),
        ),
      ),
    );
  }

  Widget _pluginCard(GithubPluginEntry entry) {
    final status = _inventory.status(entry);
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final visual = marketplaceVisualForPlugin(entry.type, colors, isDark);
    final origin = _originForPlugin(entry);
    final isDemo = status.label.startsWith('示例');
    final isForeign = status.label.startsWith('已在其他仓库');
    final isInstalled =
        !status.install && !status.update && !isDemo && !isForeign;
    final chosen = _chosen.contains(entry.url);
    final itemBusy = _busyItemKey == entry.url;
    final showCspBadges = _category == _Category.csp || _missing.isNotEmpty;
    final shownCsp = showCspBadges ? entry.csp.take(2).toList() : const <String>[];
    final extraCsp = entry.csp.length - shownCsp.length;

    final Widget trailingAction;
    if (_batchMode && status.install) {
      trailingAction = ui.Checkbox(
        key: ValueKey('plugin-check:${entry.url}'),
        value: chosen,
        onChanged: _writing
            ? null
            : (v) => setState(() => _select(entry, v == true)),
      );
    } else if (itemBusy) {
      trailingAction = const SizedBox(
        width: 24,
        height: 24,
        child: Padding(
          padding: EdgeInsets.all(2),
          child: ui.CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    } else if (status.update) {
      trailingAction = ui.FilledButton(
        key: ValueKey('plugin-update:${entry.url}'),
        onPressed: _writing ? null : () => _updateSinglePlugin(entry),
        child: const Text('更新'),
      );
    } else if (status.install) {
      trailingAction = ui.OutlinedButton(
        key: ValueKey('plugin-install:${entry.url}'),
        onPressed: _writing ? null : () => _installSinglePlugin(entry),
        child: const Text('安装'),
      );
    } else if (isDemo) {
      trailingAction = _statusTag(
        context,
        label: status.label,
        tint: isDark ? const Color(0xFFFFCA80) : const Color(0xFFB26A00),
        icon: AppIcons.lock_outline,
      );
    } else if (isForeign) {
      trailingAction = _statusTag(
        context,
        label: '其他源已装',
        tint: colors.onSurfaceVariant,
        icon: AppIcons.info_outline,
      );
    } else {
      trailingAction = _statusTag(
        context,
        label: '已安装',
        tint: isDark ? const Color(0xFF81C784) : const Color(0xFF2E7D32),
        icon: AppIcons.check_circle_outline,
      );
    }

    return _cardShell(
      key: ValueKey('plugin:${entry.url}'),
      highlighted: _batchMode && chosen,
      accentBorder: status.update,
      onTap: _writing
          ? null
          : _batchMode && status.install
          ? () => setState(() => _select(entry, !chosen))
          : () => unawaited(_openPluginDetail(entry)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              marketplaceIconBox(visual, size: 40),
              const SizedBox(width: Sp.x2 + 2),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            entry.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              color: colors.onSurface,
                            ),
                          ),
                        ),
                        if (entry.private)
                          Padding(
                            padding: const EdgeInsets.only(left: 4),
                            child: ui.Tooltip(
                              message: '私有索引源',
                              child: Icon(
                                AppIcons.lock_outline,
                                size: 14,
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ),
                        if (entry.sha256.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(left: 4),
                            child: ui.Tooltip(
                              message: '已提供 SHA-256 完整性校验',
                              child: Icon(
                                AppIcons.check_circle_outline,
                                size: 14,
                                color: colors.primary,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [
                        if (entry.version.isNotEmpty)
                          pluginVersionLabel(entry.version),
                        origin,
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.cap,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: Sp.x2),
              trailingAction,
            ],
          ),
          const SizedBox(height: Sp.x2),
          Text(
            entry.description.isNotEmpty
                ? entry.description
                : (entry.path.isNotEmpty ? entry.path : '点击查看插件详情与来源信息'),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              height: 1.4,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Sp.x2),
          Wrap(
            spacing: Sp.x1 + 2,
            runSpacing: Sp.x1,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (entry.type.isNotEmpty)
                marketplacePill(
                  context,
                  visual.label,
                  dense: true,
                  background: visual.background,
                  foreground: visual.tint,
                ),
              if (entry.loginRequired == true)
                marketplacePill(
                  context,
                  '需登录',
                  dense: true,
                  icon: AppIcons.login,
                ),
              if (status.update)
                marketplacePill(
                  context,
                  status.label,
                  dense: true,
                  background: colors.primary.withValues(
                    alpha: isDark ? 0.22 : 0.12,
                  ),
                  foreground: colors.primary,
                ),
              if (isInstalled && status.label != '已安装')
                marketplacePill(context, status.label, dense: true),
              if (isForeign)
                marketplacePill(context, status.label, dense: true),
              for (final csp in shownCsp)
                marketplacePill(
                  context,
                  '@csp $csp',
                  dense: true,
                  background: colors.primary.withValues(
                    alpha: isDark ? 0.20 : 0.10,
                  ),
                  foreground: colors.primary,
                ),
              if (extraCsp > 0)
                marketplacePill(
                  context,
                  showCspBadges ? '+$extraCsp 项能力' : '支持 ${entry.csp.length} 项能力',
                  dense: true,
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _sourceCard(MarketplaceSourceEntry entry) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final visual = marketplaceVisualForSource(colors, isDark);
    final done = _isSourceImported(entry);
    final missingDeps = _missingPluginsForSource(entry);
    final itemBusy = _busyItemKey == entry.url;
    return _cardShell(
      key: ValueKey('market-source:${entry.url}'),
      onTap: _writing ? null : () => unawaited(_openSourceDetail(entry)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              marketplaceIconBox(visual, size: 40),
              const SizedBox(width: Sp.x2 + 2),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            entry.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              color: colors.onSurface,
                            ),
                          ),
                        ),
                        if (entry.private)
                          Padding(
                            padding: const EdgeInsets.only(left: 4),
                            child: Icon(
                              AppIcons.lock_outline,
                              size: 14,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        if (entry.sha256.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(left: 4),
                            child: Icon(
                              AppIcons.check_circle_outline,
                              size: 14,
                              color: colors.primary,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [
                        entry.kind.toUpperCase(),
                        if (entry.registryName.isNotEmpty) entry.registryName,
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.cap,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: Sp.x2),
              if (itemBusy)
                const SizedBox(
                  width: 24,
                  height: 24,
                  child: Padding(
                    padding: EdgeInsets.all(2),
                    child: ui.CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else if (done)
                _statusTag(
                  context,
                  label: '已导入',
                  tint: isDark
                      ? const Color(0xFF81C784)
                      : const Color(0xFF2E7D32),
                  icon: AppIcons.check_circle_outline,
                )
              else
                ui.OutlinedButton(
                  key: ValueKey('market-source-install:${entry.url}'),
                  onPressed: _writing ? null : () => _installSource(entry),
                  child: const Text('导入'),
                ),
            ],
          ),
          if (entry.description.isNotEmpty) ...[
            const SizedBox(height: Sp.x2),
            Text(
              entry.description,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.4,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: Sp.x2),
          Wrap(
            spacing: Sp.x1 + 2,
            runSpacing: Sp.x1,
            children: [
              marketplacePill(
                context,
                visual.label,
                dense: true,
                background: visual.background,
                foreground: visual.tint,
              ),
              if (missingDeps.isNotEmpty)
                marketplacePill(
                  context,
                  '含 ${missingDeps.length} 个配套插件',
                  dense: true,
                  background: colors.primary.withValues(
                    alpha: isDark ? 0.22 : 0.12,
                  ),
                  foreground: colors.primary,
                ),
              if (entry.status == 'degraded' || entry.status == 'dead')
                marketplacePill(context, '待校验', dense: true),
            ],
          ),
        ],
      ),
    );
  }

  Widget _liveCard(MarketplaceLiveEntry entry) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final visual = marketplaceVisualForLive(colors, isDark);
    final done = _isLiveImported(entry);
    final itemBusy = _busyItemKey == entry.url;
    return _cardShell(
      key: ValueKey('market-live:${entry.url}'),
      onTap: _writing ? null : () => unawaited(_openLiveDetail(entry)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              marketplaceIconBox(visual, size: 40),
              const SizedBox(width: Sp.x2 + 2),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            entry.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              color: colors.onSurface,
                            ),
                          ),
                        ),
                        if (entry.private)
                          Padding(
                            padding: const EdgeInsets.only(left: 4),
                            child: Icon(
                              AppIcons.lock_outline,
                              size: 14,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        if (entry.sha256.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(left: 4),
                            child: Icon(
                              AppIcons.check_circle_outline,
                              size: 14,
                              color: colors.primary,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [
                        entry.kind.toUpperCase(),
                        if (entry.registryName.isNotEmpty) entry.registryName,
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.cap,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: Sp.x2),
              if (itemBusy)
                const SizedBox(
                  width: 24,
                  height: 24,
                  child: Padding(
                    padding: EdgeInsets.all(2),
                    child: ui.CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else if (done)
                _statusTag(
                  context,
                  label: '已导入',
                  tint: isDark
                      ? const Color(0xFF81C784)
                      : const Color(0xFF2E7D32),
                  icon: AppIcons.check_circle_outline,
                )
              else
                ui.OutlinedButton(
                  key: ValueKey('market-live-install:${entry.url}'),
                  onPressed: _writing ? null : () => _installLive(entry),
                  child: const Text('导入'),
                ),
            ],
          ),
          if (entry.description.isNotEmpty) ...[
            const SizedBox(height: Sp.x2),
            Text(
              entry.description,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.4,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: Sp.x2),
          marketplacePill(
            context,
            visual.label,
            dense: true,
            background: visual.background,
            foreground: visual.tint,
          ),
        ],
      ),
    );
  }

  Widget _linkedCard(MarketplaceLinkedRegistry entry) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final visual = marketplaceVisualForLinked(colors, isDark);
    final exists = _registries.any(
      (r) => r.input.toLowerCase() == entry.input.toLowerCase(),
    );
    return _cardShell(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          marketplaceIconBox(visual, size: 40),
          const SizedBox(width: Sp.x2 + 2),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w600,
                    color: colors.onSurface,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  entry.input,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: colors.onSurfaceVariant,
                  ),
                ),
                if (entry.description.isNotEmpty) ...[
                  const SizedBox(height: Sp.x1 + 2),
                  Text(
                    entry.description,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
                if (entry.fromRegistryName.isNotEmpty) ...[
                  const SizedBox(height: Sp.x1 + 2),
                  marketplacePill(
                    context,
                    '推荐自 ${entry.fromRegistryName}',
                    dense: true,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: Sp.x2),
          if (exists)
            _statusTag(
              context,
              label: '已订阅',
              tint: isDark
                  ? const Color(0xFF81C784)
                  : const Color(0xFF2E7D32),
              icon: AppIcons.check_circle_outline,
            )
          else
            ui.OutlinedButton(
              key: ValueKey('linked-registry-add:${entry.input}'),
              onPressed: _writing
                  ? null
                  : () => unawaited(
                      _manage(
                        () => SourinApi.pluginRegistriesAdd(
                          entry.input,
                          name: entry.name,
                        ),
                      ),
                    ),
              child: const Text('加入市场源'),
            ),
        ],
      ),
    );
  }

  Widget _repositoryCard(PluginRepository repo) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final visual = marketplaceVisualForRepo(colors, isDark);
    return _cardShell(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              marketplaceIconBox(visual, size: 38),
              const SizedBox(width: Sp.x2 + 2),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      repo.fullName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [
                        '★ ${repo.stars}',
                        repo.defaultBranch,
                        repo.updatedAt.split('T').first,
                      ].where((v) => v.isNotEmpty).join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.cap,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (repo.description.isNotEmpty) ...[
            const SizedBox(height: Sp.x2),
            Text(
              repo.description,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.4,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: Sp.x2),
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x1,
            children: [
              ui.OutlinedButton(
                onPressed: _writing ? null : () => _preview(repo.fullName),
                child: const Text('查看插件'),
              ),
              ui.TextButton(
                onPressed: _writing
                    ? null
                    : () => unawaited(
                        _manage(() => SourinApi.pluginRegistriesAdd(repo.fullName)),
                      ),
                child: const Text('加入市场源'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState({
    required IconData icon,
    required String title,
    String? subtitle,
    Widget? action,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Sp.x6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 36,
              color: colors.onSurfaceVariant.withValues(alpha: 0.65),
            ),
            const SizedBox(height: Sp.x2),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: colors.onSurface,
              ),
            ),
            if (subtitle != null) ...[
              const SizedBox(height: Sp.x1),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
            if (action != null) ...[
              const SizedBox(height: Sp.x3),
              action,
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSectionNav() {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: isDark
            ? colors.surfaceContainerHighest.withValues(alpha: 0.55)
            : colors.surfaceContainerHighest.withValues(alpha: 0.72),
        borderRadius: Radii.rFull,
      ),
      child: Wrap(
        spacing: 2,
        runSpacing: 2,
        children: [
          _sectionTab(
            label: _entries.isNotEmpty ? '插件 (${_entries.length})' : '插件',
            selected: _section == _Section.plugins,
            onTap: () => _switchSection(_Section.plugins),
            key: const ValueKey('market-tab-plugins'),
          ),
          if (_sources.isNotEmpty)
            _sectionTab(
              label: '聚合源 (${_sources.length})',
              selected: _section == _Section.sources,
              onTap: () => _switchSection(_Section.sources),
              key: const ValueKey('market-tab-sources'),
            ),
          if (_lives.isNotEmpty)
            _sectionTab(
              label: '直播源 (${_lives.length})',
              selected: _section == _Section.lives,
              onTap: () => _switchSection(_Section.lives),
              key: const ValueKey('market-tab-lives'),
            ),
          if (_linked.isNotEmpty)
            _sectionTab(
              label: '推荐分仓 (${_linked.length})',
              selected: _section == _Section.linked,
              onTap: () => _switchSection(_Section.linked),
              key: const ValueKey('market-tab-linked'),
            ),
          _sectionTab(
            label: 'GitHub 发现',
            selected: _search,
            onTap: () => _switchSection(_Section.search),
            key: const ValueKey('market-tab-search'),
          ),
        ],
      ),
    );
  }

  Widget _sectionTab({
    required String label,
    required bool selected,
    required VoidCallback onTap,
    Key? key,
  }) => ui.ChoiceChip(
    key: key,
    label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
    padding: const EdgeInsets.symmetric(horizontal: Sp.x3, vertical: 6),
    selected: selected,
    onSelected: _writing ? null : (_) => onTap(),
  );

  Widget _buildSearchField() => ui.TextField(
    key: const ValueKey('github-plugin-repo'),
    controller: _input,
    semanticLabel: _search ? '搜索 GitHub 仓库' : '搜索扩展或粘贴仓库与链接',
    enabled: !_writing,
    decoration: InputDecoration(
      hintText: _search ? '搜索 GitHub 仓库，留空按标签发现' : '搜索名称、能力，或粘贴仓库/链接',
      hintMaxLines: 1,
      prefixIcon: const Icon(AppIcons.search, size: 18),
      suffixIcon: _text.isNotEmpty
          ? ui.IconButton(
              tooltip: '清空',
              icon: const Icon(AppIcons.close, size: 16),
              onPressed: _writing
                  ? null
                  : () {
                      _input.clear();
                      _edit('');
                    },
            )
          : null,
      isDense: true,
    ),
    textInputAction: TextInputAction.done,
    onSubmitted: (_) {
      if (_section == _Section.plugins && _address) {
        _preview(_text);
      } else if (_search) {
        unawaited(_searchGithub());
      }
    },
    onChanged: _edit,
  );

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final wideViewport = media.size.width >= 760;
    final results = _search && !_direct;
    final preview = _previewInput != null && _entries.isNotEmpty;
    final rows = _visible;
    final sourceRows = _visibleSources;
    final liveRows = _visibleLives;
    final installable = rows
        .where((e) => _inventory.status(e).install)
        .toList();
    final updates = _entries
        .where((e) => _inventory.status(e).update)
        .toList();
    final batch = installable.where((e) => _chosen.contains(e.url)).toList();
    final ids = <String>{}, conflicts = <String>{};
    for (final e in installable) {
      if (e.id != null && !ids.add(e.id!)) conflicts.add(e.id!);
    }
    final unique = installable.where((e) => !conflicts.contains(e.id)).toList();
    final allChosen =
        unique.isNotEmpty && unique.every((e) => _chosen.contains(e.url));
    final view =
        _section == _Section.plugins && !preview && (_address || _entries.isEmpty);
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final matchedMissing = _missing.isEmpty
        ? const <String>{}
        : {
            for (final e in _entries)
              for (final c in e.csp)
                if (_missing.contains(c)) c,
          };
    final unsupportedMissingCount = _missing.length - matchedMissing.length;
    final enabledRegistries = _registries.where((r) => r.enabled).toList();
    final hasMirror = _mirrorPrefix.trim().isNotEmpty;
    final activeRegistry = _registryId == null
        ? null
        : _registries.where((r) => r.id == _registryId).firstOrNull;

    final int count = switch (_section) {
      _Section.search => _repos.length,
      _Section.sources => sourceRows.length,
      _Section.lives => liveRows.length,
      _Section.linked => _linked.length,
      _Section.plugins => rows.length,
    };

    // 顶栏右侧紧凑工具区：一键更新 + 市场源管理（含镜像状态）+ 刷新
    final headerActions = Wrap(
      spacing: Sp.x1 + 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (!_search && !_direct && updates.isNotEmpty)
          ui.FilledButton(
            key: const ValueKey('marketplace-update-all'),
            onPressed: _writing ? null : () => _apply(updates, update: true),
            child: Text('一键更新全部 (${updates.length})'),
          ),
        if (!_search && !_direct)
          ui.OutlinedButton.icon(
            key: const ValueKey('marketplace-manage-registries'),
            onPressed: _writing ? null : _openRegistryManager,
            icon: Icon(
              hasMirror ? AppIcons.bolt_outlined : AppIcons.tune,
              size: 16,
            ),
            label: Text(
              wideViewport
                  ? (enabledRegistries.isNotEmpty
                        ? '市场源 (${enabledRegistries.length})${hasMirror ? ' · 镜像' : ''}'
                        : '市场源${hasMirror ? ' · 镜像' : ''}')
                  : '市场源',
            ),
          ),
        if (!_search && !_direct)
          ui.IconButton(
            key: const ValueKey('marketplace-refresh'),
            tooltip: '刷新',
            onPressed: _writing ? null : () => _load(refresh: true),
            icon: const Icon(AppIcons.refresh, size: 19),
          ),
      ],
    );

    // 第 1 层 + 第 2 层精简头部
    final header = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (wideViewport)
          Row(
            children: [
              _buildSectionNav(),
              const SizedBox(width: Sp.x3),
              Expanded(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 260),
                  child: _buildSearchField(),
                ),
              ),
            ],
          )
        else ...[
          _buildSectionNav(),
          const SizedBox(height: Sp.x2),
          _buildSearchField(),
        ],
        if (_direct) ...[
          const SizedBox(height: Sp.x2),
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: Sp.x3,
              vertical: Sp.x2,
            ),
            decoration: BoxDecoration(
              color: colors.primary.withValues(alpha: isDark ? 0.14 : 0.08),
              borderRadius: Radii.rSm,
              border: Border.all(
                color: colors.primary.withValues(alpha: 0.35),
              ),
            ),
            child: Wrap(
              spacing: Sp.x2,
              runSpacing: Sp.x1,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Icon(AppIcons.link, size: 16, color: colors.primary),
                Text(
                  _previewInput != null
                      ? '正在预览仓库：$_previewInput'
                      : '检测到仓库或链接地址，可预览插件或订阅为市场源',
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: colors.onSurface,
                  ),
                ),
                if (_previewInput == null)
                  ui.FilledButton(
                    onPressed: _writing ? null : () => _preview(_text),
                    child: const Text('查看插件'),
                  ),
                ui.OutlinedButton(
                  onPressed: _writing
                      ? null
                      : () => unawaited(
                          _manage(() => SourinApi.pluginRegistriesAdd(_text)),
                        ),
                  child: const Text('加入市场源'),
                ),
                if (_previewInput != null)
                  ui.TextButton(
                    onPressed: _writing
                        ? null
                        : () {
                            _input.clear();
                            setState(_reset);
                            unawaited(_load());
                          },
                    child: const Text('返回市场'),
                  ),
              ],
            ),
          ),
        ],
        if (!_search &&
            (!_direct || _previewInput != null) &&
            ((_section == _Section.plugins && _entries.isNotEmpty) ||
                (_section == _Section.sources && _sources.isNotEmpty) ||
                (_section == _Section.lives && _lives.isNotEmpty))) ...[
          const SizedBox(height: Sp.x2),
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x1 + 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (_section == _Section.plugins) ...[
                for (final category in _Category.values)
                  _chip(
                    category.label,
                    _category == category,
                    () => _category = category,
                  ),
                Container(
                  width: 1,
                  height: 18,
                  color: colors.outlineVariant.withValues(alpha: 0.65),
                ),
                for (final st in _PluginStatusFilter.values)
                  _chip(
                    st.label,
                    _pluginStatus == st,
                    () => _pluginStatus = st,
                    key: ValueKey('market-status-${st.name}'),
                  ),
              ] else ...[
                for (final st in _ImportStatusFilter.values)
                  _chip(
                    st.label,
                    _importStatus == st,
                    () => _importStatus = st,
                    key: ValueKey('market-import-status-${st.name}'),
                  ),
              ],
              if (enabledRegistries.length > 1 || activeRegistry != null) ...[
                Container(
                  width: 1,
                  height: 18,
                  color: colors.outlineVariant.withValues(alpha: 0.65),
                ),
                for (final source in enabledRegistries)
                  _chip(
                    source.private ? '私有 · ${source.name}' : source.name,
                    _registryId == source.id,
                    () => _registryId =
                        _registryId == source.id ? null : source.id,
                    key: ValueKey('registry:${source.id}'),
                    icon: source.private ? AppIcons.lock_outline : null,
                  ),
              ],
              if (_section == _Section.plugins &&
                  installable.length > 1 &&
                  unique.isNotEmpty) ...[
                if (!_batchMode)
                  ui.TextButton(
                    key: const ValueKey('market-batch-toggle'),
                    onPressed: _writing
                        ? null
                        : () => setState(() => _batchMode = true),
                    child: const Text('批量选择'),
                  )
                else ...[
                  ui.TextButton(
                    onPressed: _writing
                        ? null
                        : () => setState(() {
                            if (allChosen) {
                              _chosen.clear();
                            } else {
                              _chosen.addAll(unique.map((e) => e.url));
                            }
                          }),
                    child: Text(allChosen ? '取消全选' : '全选'),
                  ),
                  ui.TextButton(
                    onPressed: _writing
                        ? null
                        : () => setState(() {
                            _batchMode = false;
                            _chosen.clear();
                          }),
                    child: const Text('退出批量'),
                  ),
                ],
              ],
            ],
          ),
        ],
        if (_section == _Section.plugins && _missing.isNotEmpty) ...[
          const SizedBox(height: Sp.x2),
          Container(
            key: const ValueKey('github-plugin-missing-banner'),
            padding: const EdgeInsets.symmetric(
              horizontal: Sp.x3,
              vertical: Sp.x2,
            ),
            decoration: BoxDecoration(
              color: colors.primary.withValues(alpha: isDark ? 0.14 : 0.08),
              borderRadius: Radii.rSm,
              border: Border.all(
                color: colors.primary.withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  AppIcons.auto_fix_high_outlined,
                  size: 18,
                  color: colors.primary,
                ),
                const SizedBox(width: Sp.x2),
                Expanded(
                  child: Text(
                    _loading
                        ? '正在匹配订阅缺失的 ${_missing.length} 类站点能力…'
                        : matchedMissing.isNotEmpty
                        ? '订阅缺少 ${_missing.length} 类站点能力：市场可补齐 ${matchedMissing.length} 类（已筛选出对应插件）${unsupportedMissingCount > 0 ? '，其余 $unsupportedMissingCount 类暂不支持' : ''}'
                        : '订阅缺少的 ${_missing.length} 类站点能力当前市场暂未收录，可查看全部插件或添加新仓库。',
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: colors.onSurface,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: Sp.x2),
                if (!_loading && unique.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(right: Sp.x1),
                    child: ui.FilledButton(
                      key: const ValueKey('github-plugin-install-missing'),
                      onPressed: _writing
                          ? null
                          : () => _apply(
                              unique,
                              update: false,
                              closeOnInstallSuccess: false,
                            ),
                      child: Text('一键补齐 (${unique.length})'),
                    ),
                  ),
                ui.TextButton(
                  key: const ValueKey('github-plugin-clear-missing'),
                  onPressed: _writing
                      ? null
                      : () => setState(() {
                          _chosen.clear();
                          _missing.clear();
                        }),
                  child: const Text('查看全部'),
                ),
              ],
            ),
          ),
        ],
        if (_section == _Section.plugins && conflicts.isNotEmpty && _batchMode) ...[
          const SizedBox(height: Sp.x1),
          Text(
            '相同标识的插件存在多个来源，请手动勾选其一。',
            style: TextStyle(fontSize: FontSizes.cap, color: colors.primary),
          ),
        ],
      ],
    );

    Widget buildBody() {
      if (_loading && count == 0) {
        return _buildEmptyState(
          icon: AppIcons.sync,
          title: '正在读取扩展市场…',
          subtitle: '正在同步市场索引与本机已安装状态',
        );
      }
      if (count == 0) {
        if (results && _page > 0) {
          return _buildEmptyState(
            icon: AppIcons.search_off,
            title: '没有找到相关 GitHub 仓库',
            subtitle: '可更换关键词，或清空输入框按默认标签发现。',
          );
        }
        if (_section == _Section.plugins &&
            (!_address || _previewInput != null)) {
          return _buildEmptyState(
            icon: AppIcons.extension_outlined,
            title: _missing.isNotEmpty
                ? '没有匹配的能力插件'
                : _entries.isNotEmpty
                ? '当前筛选条件下暂无插件'
                : '暂无可显示的扩展',
            subtitle: _missing.isNotEmpty
                ? '可添加新的插件仓库源，或查看市场中的全部插件。'
                : _entries.isNotEmpty
                ? '可切换分类、状态或清除关键词查看其他条目。'
                : '可点击刷新、配置市场源，或前往 GitHub 发现新仓库。',
            action: _entries.isNotEmpty &&
                    (_category != _Category.all ||
                        _pluginStatus != _PluginStatusFilter.all ||
                        _registryId != null ||
                        _text.isNotEmpty)
                ? ui.OutlinedButton(
                    onPressed: () {
                      _input.clear();
                      setState(() {
                        _category = _Category.all;
                        _pluginStatus = _PluginStatusFilter.all;
                        _registryId = null;
                      });
                    },
                    child: const Text('重置筛选'),
                  )
                : null,
          );
        }
        if (_section == _Section.sources) {
          return _buildEmptyState(
            icon: AppIcons.hub_outlined,
            title: '当前筛选下暂无聚合源',
            subtitle: '可重置筛选或在市场源管理中添加更多源仓库。',
          );
        }
        if (_section == _Section.lives) {
          return _buildEmptyState(
            icon: AppIcons.live_tv_outlined,
            title: '当前筛选下暂无直播源',
            subtitle: '可重置筛选或在市场源管理中添加更多源仓库。',
          );
        }
        if (_section == _Section.linked) {
          return _buildEmptyState(
            icon: AppIcons.explore_outlined,
            title: '暂无推荐分仓',
          );
        }
        return _buildEmptyState(
          icon: AppIcons.link,
          title: '点击上方「查看插件」预览该仓库',
          subtitle: '也可以直接将其加入市场源以便后续检查更新。',
        );
      }

      Widget buildItem(int index) => switch (_section) {
        _Section.search => _repositoryCard(_repos[index]),
        _Section.sources => _sourceCard(sourceRows[index]),
        _Section.lives => _liveCard(liveRows[index]),
        _Section.linked => _linkedCard(_linked[index]),
        _Section.plugins => _pluginCard(rows[index]),
      };

      return LayoutBuilder(
        builder: (context, constraints) {
          final twoColumns = constraints.maxWidth >= 660;
          final rowCount = twoColumns ? (count + 1) ~/ 2 : count;
          final hasLoadMore = results && _hasMore;
          return ListView.builder(
            padding: const EdgeInsets.fromLTRB(Sp.x5, Sp.x3, Sp.x5, Sp.x4),
            itemCount: rowCount + (hasLoadMore ? 1 : 0),
            itemBuilder: (_, rowIndex) {
              if (hasLoadMore && rowIndex >= rowCount) {
                return Padding(
                  padding: const EdgeInsets.only(top: Sp.x2),
                  child: Center(
                    child: ui.OutlinedButton(
                      onPressed: _writing || _loading
                          ? null
                          : () => _searchGithub(more: true),
                      child: const Text('加载更多'),
                    ),
                  ),
                );
              }
              if (!twoColumns) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: Sp.x2 + 2),
                  child: buildItem(rowIndex),
                );
              }
              final left = rowIndex * 2;
              final right = left + 1;
              return Padding(
                padding: const EdgeInsets.only(bottom: Sp.x3),
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: buildItem(left)),
                      const SizedBox(width: Sp.x3),
                      Expanded(
                        child: right < count
                            ? buildItem(right)
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ),
                ),
              );
            },
          );
        },
      );
    }

    final showPrimaryFooterAction =
        results ||
        view ||
        (_section == _Section.plugins && (_batchMode || batch.isNotEmpty));

    final summaryText = _progress != null
        ? _progress!
        : _section == _Section.plugins
        ? '共 $count 项${updates.isNotEmpty ? ' · ${updates.length} 项可更新' : ''}${_batchMode ? ' · 已选 ${batch.length} 项' : ''}'
        : '共 $count 项';

    return PopScope<bool>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: AppDialogShell(
        title: '扩展市场',
        subtitle: '发现与安装插件、聚合源及直播源；插件在本机运行，请只安装信任的代码。',
        icon: AppIcons.extension_outlined,
        width: 920,
        maxHeight: math.max(620.0, math.min(820.0, media.size.height * 0.86)),
        headerAction: headerActions,
        scrollable: false,
        closeEnabled: !_writing,
        onClose: _close,
        actions: Row(
          children: [
            Expanded(
              child: Text(
                summaryText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: Sp.x2),
            ui.TextButton(
              onPressed: _writing ? null : _close,
              child: Text(_changed ? '完成' : '取消'),
            ),
            if (showPrimaryFooterAction) ...[
              const SizedBox(width: Sp.x2),
              ui.FilledButton(
                key: const ValueKey('github-plugin-action'),
                onPressed: _writing
                    ? null
                    : results
                    ? () => _searchGithub()
                    : view
                    ? (_address ? () => _preview(_text) : null)
                    : (batch.isEmpty
                          ? null
                          : () => _apply(batch, update: false)),
                child: Text(
                  _progress ??
                      (results
                          ? '搜索'
                          : view
                          ? '查看插件'
                          : '安装 (${batch.length})'),
                ),
              ),
            ],
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(Sp.x5, 0, Sp.x5, Sp.x3),
              child: header,
            ),
            const ui.Divider(),
            Expanded(child: buildBody()),
          ],
        ),
      ),
    );
  }
}

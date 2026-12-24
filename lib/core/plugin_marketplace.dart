import 'app_update/semver.dart';
import 'source_origin_display.dart' show isDemoProvider;
import 'sourin_api.dart';

String pluginVersionLabel(String version) => 'v${stripTagPrefix(version)}';

// 应用发布标签会额外合并平台名、拆分 rc 序号；插件遵循 SemVer 原始标识符顺序。
bool isNewerPluginVersion(String remote, String local) {
  final next = SemVer.tryParse(remote);
  final current = SemVer.tryParse(local);
  if (next == null || current == null) return false;
  if (next.major != current.major ||
      next.minor != current.minor ||
      next.patch != current.patch ||
      !next.isPreRelease ||
      !current.isPreRelease) {
    return next.compareTo(current) > 0;
  }
  final left = next.preRelease;
  final right = current.preRelease;
  for (var i = 0; i < left.length && i < right.length; i++) {
    final a = left[i], b = right[i];
    if (a == b) continue;
    if (a is int) return b is int && a > b;
    return b is int || (a as String).compareTo(b as String) > 0;
  }
  return left.length > right.length;
}

String pluginSourceLabel(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return '本地';
  if ((uri.host == 'raw.githubusercontent.com' || uri.host == 'github.com') &&
      uri.pathSegments.length >= 2) {
    return uri.pathSegments.take(2).join('/');
  }
  return uri.host;
}

typedef MarketplaceStatus = ({bool install, bool update, String label});

/// 只认本机安装来源，不把插件声明的 upstream、展示名称或同域名视为授权。
class MarketplaceInventory {
  final _versions = <String, String>{};
  final _sources = <String, String>{};
  final _urls = <String>{};
  final _labels = <String, String>{};

  void sync(
    PluginListResult local,
    Map<String, String> sources,
    List<GithubPluginEntry> entries,
  ) {
    _versions
      ..clear()
      ..addEntries(
        local.plugins.map((p) => MapEntry(p.id.trim(), p.version.trim())),
      );
    _sources
      ..clear()
      ..addAll(sources);
    _urls
      ..clear()
      ..addAll(sources.values.map((url) => url.trim()));
    _labels
      ..clear()
      ..addEntries(
        entries
            .where((e) => e.registryName.isNotEmpty)
            .map((e) => MapEntry(e.url, e.registryName)),
      );
  }

  void installed(String url, PluginInstallResult result) {
    _urls.add(url);
    final resolved = result.resolvedUrl;
    if (resolved != null) _urls.add(resolved);
    // 回执可补齐尚未刷新的本机列表，不能覆盖刚读取的更新版本或来源。
    _versions.putIfAbsent(result.id, () => result.version);
    if (result.version.isNotEmpty) {
      _sources.putIfAbsent(result.id, () => url);
    }
  }

  void updated(String id, String version) => _versions[id] = version;

  MarketplaceStatus status(GithubPluginEntry entry) {
    final id = entry.id;
    if (id != null && isDemoProvider(id)) {
      return (install: false, update: false, label: '示例 · 仅查看');
    }
    final version = _versions[id];
    final source = _sources[id];
    if (source != null && source.isNotEmpty && source != entry.url) {
      final origin = _labels[source] ?? pluginSourceLabel(source);
      return (install: false, update: false, label: '已在其他仓库安装（来源：$origin）');
    }
    if (version == null && source == null && !_urls.contains(entry.url)) {
      return (install: true, update: false, label: '');
    }
    if (version == null || version.isEmpty) {
      return (install: false, update: false, label: '已安装');
    }
    final old = pluginVersionLabel(version);
    final update =
        source == entry.url && isNewerPluginVersion(entry.version, version);
    return (
      install: false,
      update: update,
      label: update
          ? '可更新 $old → ${pluginVersionLabel(entry.version)}'
          : '已安装 $old',
    );
  }
}

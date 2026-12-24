// ═══════════════════════════════════════════════════════════════════════
//  GitHub Release 的解析 + 按平台挑选资产
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么**解析**与**下载**分成两个文件
//
// 解析是纯函数（JSON 字符串 ⇒ 对象），用录制夹具就能测；
// 下载是 IO。混在一起时，网络不通的那天连解析都测不了。

import 'dart:io' show Platform;

import 'semver.dart';

final RegExp _validReleaseAssetNameRe = RegExp(r'^[A-Za-z0-9._-]+$');
final RegExp _windowsReservedDeviceNameRe = RegExp(
  r'^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)',
  caseSensitive: false,
);

/// 校验 GitHub Release 资产文件名是否严格为安全 basename。
///
/// 拒绝路径分隔符（`/`、`\`）、`..`、隐藏/尾点名、特殊字符、超长名及 Windows 保留设备名。
bool isValidReleaseAssetName(String name) {
  if (name.isEmpty || name.length > 180) return false;
  if (name == '.' || name == '..') return false;
  if (name.startsWith('.') || name.endsWith('.')) return false;
  if (name.contains('/') || name.contains('\\') || name.contains('..')) {
    return false;
  }
  if (!_validReleaseAssetNameRe.hasMatch(name)) return false;
  if (_windowsReservedDeviceNameRe.hasMatch(name)) return false;
  return true;
}

/// 在 [updatesDirPath] 下安全解析资产文件路径，二次断言落点严格位于该目录内。
String? resolveUpdateAssetPath(String updatesDirPath, String assetName) {
  if (!isValidReleaseAssetName(assetName)) return null;
  final dirTrimmed = updatesDirPath.replaceAll(RegExp(r'[\\/]+$'), '');
  if (dirTrimmed.isEmpty) return null;
  final candidate = '$dirTrimmed${Platform.pathSeparator}$assetName';
  final normDir = _normalizePathForContainment(dirTrimmed);
  final normCandidate = _normalizePathForContainment(candidate);
  if (normDir == null || normCandidate == null) return null;
  final expected = '$normDir/$assetName';
  if (normCandidate != expected) return null;
  return candidate;
}

String? _normalizePathForContainment(String path) {
  final unified = path.replaceAll('\\', '/');
  final isAbsUnix = unified.startsWith('/');
  final driveMatch = RegExp(r'^([A-Za-z]:)/').firstMatch(unified);
  final prefix = driveMatch != null ? driveMatch.group(1)! : (isAbsUnix ? '' : null);
  final rest = driveMatch != null
      ? unified.substring(2)
      : (isAbsUnix ? unified.substring(1) : unified);
  final stack = <String>[];
  for (final seg in rest.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (stack.isEmpty) return null;
      stack.removeLast();
      continue;
    }
    stack.add(seg);
  }
  if (prefix == null) return stack.join('/');
  if (prefix.isEmpty) return '/${stack.join('/')}';
  return '$prefix/${stack.join('/')}';
}

/// 一个可下载的资产
class ReleaseAsset {
  const ReleaseAsset({
    required this.name,
    required this.size,
    required this.url,
    required this.browserUrl,
    this.digest = '',
  });

  /// 文件名（CI 里给的名字）
  final String name;

  /// 字节数（GitHub 的 `size` 字段）
  final int size;

  /// 直链（`browser_download_url`），下载用这个
  final String url;

  /// 打开在浏览器里的页面（Android 降级方案用）
  final String browserUrl;

  /// ★ CR-04：GitHub 给这条资产算的摘要，形如 `sha256:<hex>`
  ///
  /// 有它就能**离线**证明下载到的文件没被替换 —— 不必再去取
  /// `SHA256SUMS.txt`（那次请求必须直连可信源，而镜像用户恰恰直连不通）。
  /// 老 Release / 别的源没有这个字段，为空串 ⇒ 退回校验表那条路。
  final String digest;

  /// 人类可读的体积（`28.4 MB`）
  String get prettySize {
    if (size <= 0) return '';
    const units = ['B', 'KB', 'MB', 'GB'];
    var v = size.toDouble();
    var i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    return i == 0 ? '${v.toStringAsFixed(0)} ${units[i]}'
                  : '${v.toStringAsFixed(1)} ${units[i]}';
  }
}

/// 一个 Release
class ReleaseInfo {
  const ReleaseInfo({
    required this.tag,
    required this.name,
    required this.notes,
    required this.assets,
    required this.prerelease,
    required this.htmlUrl,
    required this.publishedAt,
  });

  final String tag;
  final String name;

  /// 版本说明（Markdown 原文）
  final String notes;
  final List<ReleaseAsset> assets;
  final bool prerelease;
  final String htmlUrl;
  final DateTime? publishedAt;

  /// 规范化后的版本号（`v1.2.3` ⇒ `1.2.3`）
  String get version => stripTagPrefix(tag);

  /// 展示用的标题（没有 title 就用 tag）
  String get displayTitle => name.trim().isEmpty ? tag : name.trim();
}

/// 解析失败（网络返回的不是预期结构）
class ReleaseParseException implements Exception {
  ReleaseParseException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 解析 `releases/latest`（或 `releases` 列表的第一项）的 JSON
ReleaseInfo parseReleaseJson(Map<String, dynamic> json) {
  final tag = (json['tag_name'] ?? '').toString();
  if (tag.isEmpty) throw ReleaseParseException('发布信息里没有版本号');

  final rawAssets = json['assets'];
  final assets = <ReleaseAsset>[];
  if (rawAssets is List) {
    for (final a in rawAssets) {
      if (a is! Map) continue;
      final url = (a['browser_download_url'] ?? '').toString();
      if (url.isEmpty) continue;
      final assetName = (a['name'] ?? '').toString();
      if (!isValidReleaseAssetName(assetName)) continue;
      assets.add(ReleaseAsset(
        name: assetName,
        size: _asInt(a['size']),
        url: url,
        browserUrl: (a['html_url'] ?? url).toString(),
        // 原样存下来（形如 `sha256:<hex>`），规整与判定在 verifySha256 里做
        digest: (a['digest'] ?? '').toString(),
      ));
    }
  }
  DateTime? published;
  final p = (json['published_at'] ?? '').toString();
  if (p.isNotEmpty) published = DateTime.tryParse(p)?.toLocal();

  return ReleaseInfo(
    tag: tag,
    name: (json['name'] ?? '').toString(),
    notes: (json['body'] ?? '').toString(),
    assets: assets,
    prerelease: json['prerelease'] == true,
    htmlUrl: (json['html_url'] ?? '').toString(),
    publishedAt: published,
  );
}

/// 解析 `releases` 列表（勾选「包含预发布」时用）
List<ReleaseInfo> parseReleaseListJson(List<dynamic> json) {
  final out = <ReleaseInfo>[];
  for (final e in json) {
    if (e is! Map) continue;
    try {
      out.add(parseReleaseJson(e.cast<String, dynamic>()));
    } on ReleaseParseException {
      // 单条坏数据不该让整个列表消失
    }
  }
  // 列表默认按创建时间倒序，但我们**按版本号**自己排 —— 语义更可靠
  out.sort((a, b) {
    final x = SemVer.tryParse(a.tag);
    final y = SemVer.tryParse(b.tag);
    if (x == null || y == null) return b.publishedAt?.compareTo(a.publishedAt ?? DateTime(2000)) ?? 0;
    return y.compareTo(x);
  });
  return out;
}

int _asInt(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  return int.tryParse('$v') ?? 0;
}

/// 下载哪个平台
enum UpdatePlatform { windows, android, androidTv, macos, ios, unsupported }

ReleaseInfo? selectNewerRelease(
  Iterable<ReleaseInfo> releases, {
  required String current,
  required (UpdatePlatform, String?)? target,
}) {
  final installed = SemVer.tryParse(current);
  if (installed == null) return null;
  var bestVersion = installed;
  ReleaseInfo? best;
  for (final release in releases) {
    final version = SemVer.tryParse(release.tag);
    if (version == null || version.compareTo(bestVersion) <= 0) continue;
    if (target != null &&
        selectAsset(release, target.$1, abi: target.$2) == null) {
      continue;
    }
    best = release;
    bestVersion = version;
  }
  return best;
}

/// 按平台挑资产；挑不到返回 null（UI 据此显示「无可用安装包」）
///
/// # CI 的产物名（与 `.github/workflows/build.yml` 逐字对齐）
/// ```text
/// Windows   Sourin-Setup-<ver>.exe          安装包（优先）
///            sourin-windows-<tag>.zip        免安装
/// macOS      sourin-macos-<tag>.dmg          拖拽安装
///            sourin-macos-<tag>.zip          兜底
/// Android    sourin-android-arm64-<tag>.apk
///            sourin-android-armv7-<tag>.apk
/// ```
///
/// ⚠️ Android TV 与手机**同一个 APK**（CI 只出一个包），所以
///   [UpdatePlatform.androidTv] 与 android 共用选择逻辑 ——
///
/// # 排序策略：先按名字筛出候选，再按偏好顺序取第一个
/// （不写死「一定要 arm64」：设备 ABI 的判定在
///  `selectForAbi`，把「平台」与「架构」两件事分开才好测。）
ReleaseAsset? selectAsset(
  ReleaseInfo release,
  UpdatePlatform platform, {
  String? abi,
}) {
  final byName = release.assets;
  if (byName.isEmpty) return null;

  switch (platform) {
    case UpdatePlatform.unsupported:
    case UpdatePlatform.ios:
      return null;

    case UpdatePlatform.windows:
      // 安装包优先 —— 免安装 zip 对普通用户是「不知道放哪」
      final setup = _firstWhere(byName, (a) {
        final n = a.name.toLowerCase();
        return n.startsWith('sourin-setup-') && n.endsWith('.exe');
      });
      if (setup != null) return setup;
      return _firstWhere(byName, (a) => a.name.toLowerCase().endsWith('.exe'));

    case UpdatePlatform.macos:
      final dmg = _firstWhere(byName, (a) => a.name.toLowerCase().endsWith('.dmg'));
      if (dmg != null) return dmg;
      return _firstWhere(byName, (a) {
        final name = a.name.toLowerCase();
        return name.endsWith('.zip') && _macPlatform.hasMatch(name);
      });

    case UpdatePlatform.android:
    case UpdatePlatform.androidTv:
      return selectForAbi(byName, abi);
  }
}

final _macPlatform = RegExp(r'(?:^|[._-])(?:macos|darwin|osx)[._-]');

ReleaseAsset? selectForAbi(List<ReleaseAsset> assets, String? abi) {
  final target = abi?.trim().toLowerCase() ?? '';
  final byAbi = <String, ReleaseAsset>{};
  ReleaseAsset? first;
  for (final asset in assets) {
    final name = asset.name.toLowerCase();
    if (!name.endsWith('.apk')) continue;
    first ??= asset;
    final match = _apkArchitecture.firstMatch(name);
    if (match != null) byAbi[_canonicalAbi(match[1]!)] ??= asset;
  }
  if (target.isNotEmpty) {
    return byAbi[_canonicalAbi(target)] ?? byAbi['universal'];
  }
  return byAbi['arm64-v8a'] ??
      byAbi['armeabi-v7a'] ??
      byAbi['universal'] ??
      first;
}

final _apkArchitecture = RegExp(
  r'(?:^|[._-])(arm64-v8a|arm64|aarch64|armeabi-v7a|armv7a?|armeabi|x86[_-]64|x64|x86|riscv64|universal)(?=[._-]|$)',
);

String _canonicalAbi(String abi) => switch (abi) {
  'arm64' || 'aarch64' => 'arm64-v8a',
  'armv7' || 'armv7a' || 'armeabi' => 'armeabi-v7a',
  'x64' || 'x86-64' => 'x86_64',
  _ => abi,
};

ReleaseAsset? _firstWhere(
  List<ReleaseAsset> assets,
  bool Function(ReleaseAsset) test,
) {
  for (final a in assets) {
    if (test(a)) return a;
  }
  return null;
}

/// 解析 `SHA256SUMS.txt`（`<hex>  <文件名>` 每行一条）
///
/// ⚠️ 文件里通常混着**别的平台**的条目（三个平台的包都在里面），
///   所以只查我们要下的那个文件名，别把整张表当"白名单"。
Map<String, String> parseSha256Sums(String text) {
  final out = <String, String>{};
  for (final line in text.split(RegExp(r'[\r\n]+'))) {
    final t = line.trim();
    if (t.isEmpty || t.startsWith('#')) continue;
    // shasum 的格式可能是 `hash *file`（二进制模式带星号）
    final m = RegExp(r'^\*?([0-9a-fA-F]{64})\s+(.+)$').firstMatch(t);
    if (m == null) continue;
    out[m.group(2)!.trim()] = m.group(1)!.toLowerCase();
  }
  return out;
}

/// 从 `SHA256SUMS.txt` 里取某个文件的期望摘要
String? expectedSha256(Map<String, String> sums, String fileName) {
  final direct = sums[fileName];
  if (direct != null) return direct;
  // Windows 的安装包名里带版本号（`Sourin-Setup-1.0.0.exe`），
  // 退一步按「去掉版本号后的形状」匹配，避免大小写/前缀差异。
  for (final e in sums.entries) {
    if (e.key.toLowerCase() == fileName.toLowerCase()) return e.value;
  }
  return null;
}

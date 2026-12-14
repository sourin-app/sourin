import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'ui_prefs.dart';

const String _providerRemarksPrefsKey = 'sourin.provider.remarks.v1';
const int kMaxProviderRemarkLength = 60;

/// Built-in / CSP English class names -> readable Chinese display names.
/// Only used when the provider's own name is an English class identifier.
const Map<String, String> _cspChineseNames = <String, String>{
  'AList': 'AList 网盘',
  'ALLLive': '直播聚合',
  'App3Q': '3Q 影视',
  'App99': '99 影视',
  'AppDrama': '热剧影视',
  'AppFox': '狐狸影视',
  'AppGet': '魔方影视',
  'AppLY': '梨园戏曲',
  'AppQi': '齐家影视',
  'AppRJ': '热剧影院',
  'AppSy': '速影影视',
  'AppYQK': '一起看影视',
  'AppYs': '通用影视',
  'AppYsV2': '电影天堂',
  'Bdjmcc': '北斗影视',
  'Bili': '哔哩合集',
  'BiliYS': '哔哩影视',
  'Config': '配置中心',
  'Czsapp': '厂长影视',
  'Djlh': '轮回 DJ 音乐',
  'Djuu': '呦呦 DJ 音乐',
  'Douban': '豆瓣推荐',
  'Duboku': '毒布谷影视',
  'FirstAid': '急救科普',
  'GuanYing': '观影 4K',
  'GuiGui': '鬼鬼网盘搜',
  'Gulu': '咕噜咕噜',
  'Guoguo': '果果短剧',
  'HDMoli': '魔力高清',
  'HJZhenCai': '花卷网盘',
  'Hxq': '好戏影院',
  'Ikanbot': '爱看影视',
  'Ixcyy': '星辰影院',
  'Jpys': '金牌影视',
  'JuheSo': '聚合网盘搜',
  'Juying': '聚影资源',
  'Kanya': '看呀影视',
  'Kuwo': '酷我音乐',
  'Libvio': 'Libvio 影视',
  'LocalFile': '本地文件',
  'Mipansou': '觅盘搜索',
  'Pan115': '115 网盘',
  'Pan123': '123 网盘',
  'PanAli': '阿里云盘',
  'PanBaidu': '百度网盘',
  'PanGuangya': '光鸭云盘',
  'PanQuark': '夸克网盘',
  'PanShare': '网盘分享库',
  'PanSou': '盘搜聚合',
  'PanTianyi': '天翼云盘',
  'PanUC': 'UC 网盘',
  'PanWebShare': '网盘分享站',
  'PanXunlei': '迅雷云盘',
  'Pomo': '蓝光原盘',
  'Push': '手机推送',
  'QingtingFM': '蜻蜓 FM',
  'Qiwei': '奇味影视',
  'QuPanSo': '趣盘搜',
  'RenRen': '人人影视',
  'SaoHuo': '骚火电影',
  'SeedHub': 'SeedHub 资源',
  'ShortHaokan': '好看短剧',
  'ShortHema': '河马短剧',
  'ShortQimao': '七猫短剧',
  'ShortWeiguan': '围观短剧',
  'ShortXingya': '星芽短剧',
  'ShuangXing': '双星 4K',
  'Sou4K': '搜 4K 网盘',
  'SouJu': '搜聚影视',
  'Sports88': '88 看球',
  'SportsFeiqiu': '飞球体育',
  'SportsGuazi': '瓜子体育',
  'SportsKafei': '咖啡体育',
  'TingBokan': '博看听书',
  'TingJinxia': '堇夏听书',
  'TingHai': '听海听书',
  'TingShijie': '世界听书',
  'Web1905': '1905 电影网',
  'WebDAV': 'WebDAV 片源',
  'Wn4k': '蜗牛 4K',
  'Wogg': '玩偶网盘',
  'Wwys': '农民影视',
  'XBPQ': 'XBPQ 规则源',
  'XingGuang': '星光影视',
  'XpgApp': '小苹果影视',
  'Yidong4K': '移动 4K',
  'Yinhai': '音海网盘搜',
  'Yuetingba': '悦听吧',
  'YunDuo': '云朵影视',
  'Zhinan': '4K 指南',
  '4KZhinan': '4K 指南',
};

final RegExp _cjkPattern = RegExp(r'[\u4e00-\u9fff]');
final RegExp _wordBoundaryPattern = RegExp(
  r'(?<=[a-z])(?=[A-Z])|(?<=[A-Z0-9])(?=[A-Z][a-z])',
);
final RegExp _importedCspIdPattern = RegExp(
  r'^csp-([a-z0-9_]+)-[0-9a-f]{8}(?:-[1-9][0-9]*)?$',
);

final Map<String, String> _cspLowerNames = <String, String>{
  for (final entry in _cspChineseNames.entries)
    entry.key.toLowerCase(): entry.value,
};

final Map<String, String> _builtinIdChineseNames = <String, String>{
  for (final entry in _cspChineseNames.entries)
    'csp-${entry.key.replaceAll(_wordBoundaryPattern, '-').toLowerCase()}':
        entry.value,
};

String _stripDecorations(String raw) {
  final cleaned = raw
      .replaceFirst(RegExp(r'^[^\p{L}\p{N}]+', unicode: true), '')
      .replaceAll(RegExp(r'\s*[丨|｜]\s*'), ' · ')
      .trim();
  return cleaned.isEmpty ? raw.trim() : cleaned;
}

String? _lookupChineseForToken(String token) {
  final trimmed = token.trim();
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  final direct = _cspChineseNames[trimmed] ?? _cspLowerNames[lower];
  if (direct != null) return direct;
  if (lower.startsWith('csp_')) {
    final cls = trimmed.substring(4).split(RegExp(r'[?&#]')).first.trim();
    return _cspChineseNames[cls] ?? _cspLowerNames[cls.toLowerCase()];
  }
  final builtin = _builtinIdChineseNames[lower];
  if (builtin != null) return builtin;
  final imported = _importedCspIdPattern.firstMatch(lower)?.group(1);
  if (imported != null) {
    final normalized = imported.replaceAll('_', '');
    return _cspLowerNames[imported] ??
        _cspLowerNames[normalized] ??
        _builtinIdChineseNames['csp-$imported'];
  }
  return null;
}

/// Convert raw provider name / English CSP class name into a readable Chinese label.
/// Existing Chinese names from subscriptions are preserved after stripping noisy prefixes.
String chineseSourceNameFor(String label, {String? providerId}) {
  final cleaned = _stripDecorations(label);
  if (cleaned.isNotEmpty && _cjkPattern.hasMatch(cleaned)) {
    return cleaned;
  }
  final byLabel = _lookupChineseForToken(cleaned);
  if (byLabel != null) return byLabel;
  if (providerId != null && providerId.trim().isNotEmpty) {
    final byId = _lookupChineseForToken(providerId);
    if (byId != null) return byId;
  }
  return cleaned.isEmpty ? (providerId?.trim() ?? '') : cleaned;
}

/// Lightweight persisted custom remarks per provider id (stored in [UiPrefs]).
class ProviderRemarks {
  ProviderRemarks._();

  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static Map<String, String> _readAll() {
    final raw = UiPrefs.get(_providerRemarksPrefsKey);
    if (raw == null || raw.trim().isEmpty) return <String, String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, String>{};
      final result = <String, String>{};
      for (final entry in decoded.entries) {
        final key = entry.key.toString().trim();
        final value = entry.value?.toString().trim() ?? '';
        if (key.isNotEmpty && value.isNotEmpty) {
          result[key] = value;
        }
      }
      return result;
    } catch (_) {
      return <String, String>{};
    }
  }

  static String of(String providerId) {
    final id = providerId.trim();
    if (id.isEmpty) return '';
    return _readAll()[id] ?? '';
  }

  static Map<String, String> all() => Map<String, String>.unmodifiable(_readAll());

  static void set(String providerId, String remark) {
    final id = providerId.trim();
    if (id.isEmpty) return;
    final trimmed = remark.trim();
    final clipped = trimmed.length > kMaxProviderRemarkLength
        ? trimmed.substring(0, kMaxProviderRemarkLength)
        : trimmed;
    final map = _readAll();
    if (clipped.isEmpty) {
      map.remove(id);
    } else {
      map[id] = clipped;
    }
    if (map.isEmpty) {
      UiPrefs.remove(_providerRemarksPrefsKey);
    } else {
      UiPrefs.set(_providerRemarksPrefsKey, jsonEncode(map));
    }
    revision.value++;
  }
}

/// Format a provider display name with optional custom remark suffix.
String formatProviderDisplayName(
  String label, {
  String? providerId,
  bool includeRemark = false,
}) {
  final base = chineseSourceNameFor(label, providerId: providerId);
  if (!includeRemark || providerId == null || providerId.trim().isEmpty) {
    return base;
  }
  final remark = ProviderRemarks.of(providerId);
  if (remark.isEmpty) return base;
  return '$base（$remark）';
}

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../../core/source_discovery.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import 'miuix_controls.dart' as ui;

// These are source identities, not login routes. PanShare can serve several drives.
const _driveKinds = {
  'PanQuark': 'quark',
  'PanUC': 'uc',
  'PanBaidu': 'baidu',
  'PanAli': 'aliyun',
  'Pan115': '115',
  'Pan123': '123',
  'PanTianyi': 'tianyi',
  'PanGuangya': 'guangya',
  'PanXunlei': 'xunlei',
};
const _shareSources = {
  'PanShare',
  'PanWebShare',
  'PanSou',
  'Wogg',
  'QuPanSo',
  'JuheSo',
  'Mipansou',
  'Yinhai',
  '4KZhinan',
  'GuiGui',
  'ShuangXing',
  'Sou4K',
  'Wn4k',
  'GuanYing',
  'XingGuang',
  'Pomo',
  'Qiwei',
  'SeedHub',
  'Libvio',
  'Yidong4K',
  'HJZhenCai',
  'Juying',
  'HDMoli',
  'RenRen',
};

// state.rs uses kebab-case for builtins; TVBox imports use class + name CRC32.
final _classLabels = <String, String>{
  for (final entry in _driveKinds.entries) entry.key: _kindLabels[entry.value]!,
  for (final name in _shareSources)
    name: name == 'Yidong4K' ? '移动' : '网盘',
};
final _wordBoundary = RegExp(
  r'(?<=[a-z])(?=[A-Z])|(?<=[A-Z0-9])(?=[A-Z][a-z])',
);
final _builtinLabels = <String, String>{
  for (final entry in _classLabels.entries)
    'csp-${entry.key.replaceAll(_wordBoundary, '-').toLowerCase()}':
        entry.value,
};
final _importedLabels = <String, String>{
  for (final entry in _classLabels.entries)
    entry.key.toLowerCase(): entry.value,
};
final _importedId = RegExp(r'^csp-([a-z0-9_]+)-[0-9a-f]{8}(?:-[1-9][0-9]*)?$');

String? sourcePanLabel({String? providerId, String? api}) {
  if (api == null && providerId != null && providerId.startsWith('github-')) {
    api = SourceDiscoveryService.current.value?.installedApiFor(providerId);
  }
  final value = api?.trim() ?? '';
  if (value.isNotEmpty) {
    if (!value.startsWith('csp_')) return null;
    final name = value.substring(4).split(RegExp('[?&#]')).first.trim();
    return _classLabels[name];
  }
  if (providerId == null) return null;
  return _builtinLabels[providerId] ??
      _importedLabels[_importedId.firstMatch(providerId)?.group(1)];
}

// Only personal-drive adapters own opaque file IDs. A source that can return
// shares can also return direct media or magnets, so its badge is not evidence.
String? opaqueFilePanLabel(String providerId, String episodeId) {
  final label = sourcePanLabel(providerId: providerId);
  if (label == null || !_kindLabels.containsValue(label)) return null;
  final id = episodeId.trim();
  if (id.isEmpty || id.contains('://') || id.contains('|') || id.contains('\u0001')) {
    return null;
  }
  if (id.contains(':')) {
    if (label == _kindLabels['baidu'] && RegExp(r'^bd-file:[1-9]\d*$').hasMatch(id)) {
      return label;
    }
    if (label != _kindLabels['quark'] && label != _kindLabels['uc']) return null;
    if (!RegExp(r'^share:[^:]+:[^:]+(:.*)?$').hasMatch(id)) return null;
  }
  return label;
}

const _kindLabels = {
  'quark': '夸克',
  'uc': 'UC',
  'baidu': '百度',
  'aliyun': '阿里',
  '115': '115',
  '123': '123',
  'tianyi': '天翼',
  'guangya': '光鸭',
  'xunlei': '迅雷',
};

// Keep the player preflight and visible labels on the same host boundaries.
const panShareHostKinds = {
  'pan.quark.cn': 'quark',
  'drive.uc.cn': 'uc',
  'pan.baidu.com': 'baidu',
  'aliyundrive.com': 'aliyun',
  'alipan.com': 'aliyun',
  '123pan.com': '123',
  '123684.com': '123',
  '123pan.cn': '123',
  '115.com': '115',
  '115cdn.com': '115',
  'anxia.com': '115',
  'cloud.189.cn': 'tianyi',
  'guangyapan.com': 'guangya',
  'pan.xunlei.com': 'xunlei',
  'xunlei.com': 'xunlei',
};

String? panShareHostKind(Uri uri) {
  if (uri.scheme != 'https' && uri.scheme != 'http') return null;
  final host = uri.host.toLowerCase();
  for (final entry in panShareHostKinds.entries) {
    if (host == entry.key || host.endsWith('.${entry.key}')) return entry.value;
  }
  return null;
}

String? linePanLabel(String id, {String? checkedKind}) {
  final checked = _kindLabels[checkedKind];
  if (checked != null) return checked;
  // Aggregation prefixes the native episode ID with a child ID and '::'.
  var value = id.startsWith('tvbox-line:')
      ? id
      : id.replaceFirst(RegExp(r'^[\w-]+::'), '');
  if (value.startsWith('tvbox-line:')) {
    // Native TVBox leaves the first line bare and numbers later HTTP URLs.
    final line = RegExp(r'^tvbox-line:([1-9][0-9]*):').firstMatch(value);
    if (line == null || int.tryParse(line[1]!) == null) return null;
    value = value.substring(line.end);
    if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(value)) {
      return null;
    }
  } else if (value.startsWith('pan|') || value.startsWith('res|')) {
    value = value.substring(4);
  } else if (value.contains('\u0001')) {
    value = value.split('\u0001').last;
  }
  final isFile = value.startsWith('panfile:');
  if (isFile || value.startsWith('app99:')) {
    if (value.length > 8192) return null;
    try {
      final encoded = base64Url.normalize(value.substring(isFile ? 8 : 6));
      final data = jsonDecode(utf8.decode(base64Url.decode(encoded)));
      if (data is! Map) return null;
      if (isFile) {
        final control = RegExp(r'[\x00-\x1f\x7f-\x9f]');
        for (final key in const ['fid', 'share_id', 'passcode']) {
          final field = data[key];
          if (field is! String ||
              (key != 'passcode' && field.isEmpty) ||
              control.hasMatch(field)) {
            return null;
          }
        }
        return _kindLabels[data['kind']];
      }
      if (data['url'] is! String ||
          data['code'] is! String ||
          data['title'] is! String ||
          data['index'] is! int)
        return null;
      value = data['url'] as String;
    } on FormatException {
      return null;
    }
  }
  final uri = Uri.tryParse(value);
  if (uri == null || uri.userInfo.isNotEmpty) return null;
  // Yidong4K shares are display-only: the native preflight does not handle 139.
  if (uri.scheme == 'https' &&
      uri.host == 'yun.139.com' &&
      uri.path == '/shareweb/' &&
      uri.fragment.startsWith('/w/i/') &&
      uri.fragment.length > 5)
    return '移动';
  final kind = panShareHostKind(uri);
  if (kind == null) return null;
  final path = uri.path.split('/');
  if (path.length < 3 || path[2].isEmpty) return null;
  if (path[1] != 's' &&
      !(kind == 'tianyi' && path[1] == 't') &&
      !(kind == 'guangya' && path[1] == 'pan')) {
    return null;
  }
  return _kindLabels[kind];
}

Widget sourcePanRow({
  String? providerId,
  required String api,
  required Text text,
}) {
  final label = sourcePanLabel(providerId: providerId, api: api);
  if (label == null) return text;
  return Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      SourcePanBadge(label: label),
      const SizedBox(width: Sp.x1),
      Expanded(child: text),
    ],
  );
}

class SourcePanBadge extends StatelessWidget {
  const SourcePanBadge({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final tint = colors.brightness == Brightness.dark
        ? const Color(0xff9dbfff)
        : Color.alphaBlend(const Color(0x1f000000), colors.primary);
    final title = switch (label) {
      '网盘' => '网盘源',
      '移动' || '阿里' || '天翼' || '光鸭' || '迅雷' => '${label}云盘',
      _ => '${label}网盘',
    };
    return ui.Tooltip(
      message: title,
      child: Semantics(
        label: title,
        excludeSemantics: true,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.cloud_outlined, size: 15, color: tint),
            const SizedBox(width: 2),
            Text(
              label,
              maxLines: 1,
              style: TextStyle(
                color: tint,
                fontSize: FontSizes.cap,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

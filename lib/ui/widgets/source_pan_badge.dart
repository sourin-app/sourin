import 'dart:convert';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/models.dart' show Episode;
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
  'Pan139': 'caiyun',
  'PanCaiyun': 'caiyun',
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
  'caiyun': '移动',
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
  'yun.139.com': 'caiyun',
  'caiyun.139.com': 'caiyun',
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
          data['index'] is! int) {
        return null;
      }
      value = data['url'] as String;
    } on FormatException {
      return null;
    }
  }
  final uri = Uri.tryParse(value);
  if (uri == null || uri.userInfo.isNotEmpty) return null;
  final kind = panShareHostKind(uri);
  if (kind == null) return null;
  if (kind == 'caiyun') {
    final fragPath = uri.fragment.split('?').first;
    final rawPath = fragPath.isNotEmpty ? fragPath : uri.path;
    final match = RegExp(r'^/(?:w|m)/i/([^/?#]+)$').firstMatch(rawPath);
    if (match == null || match.group(1)!.isEmpty) return null;
    return _kindLabels[kind];
  }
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

final RegExp _kQuarkWordRe = RegExp(r'(?:^|[^a-z])quark(?:[^a-z]|$)');
final RegExp _kBaiduWordRe = RegExp(r'(?:^|[^a-z])baidu(?:[^a-z]|$)');
final RegExp _kAliWordRe = RegExp(r'(?:^|[^a-z])ali(?:yun|pan)(?:[^a-z]|$)');
final RegExp _kUcWordRe = RegExp(r'(?:^|[^a-z])uc(?:[^a-z]|$)');
final RegExp _kXunleiWordRe = RegExp(r'(?:^|[^a-z])xunlei(?:[^a-z]|$)');
final RegExp _kTianyiWordRe = RegExp(r'(?:^|[^a-z])(?:tianyi|cloud189)(?:[^a-z]|$)');
final RegExp _kGuangyaWordRe = RegExp(r'(?:^|[^a-z])guangya(?:[^a-z]|$)');
final RegExp _kYidongWordRe = RegExp(
  r'(?:^|[^a-z])(?:yidong(?:4k)?|caiyun)(?:[^a-z]|$)',
);
final RegExp _kYidongShortLineRe = RegExp(
  r'^(?:#\d+\s*)?移动(?:[\s#_-]*\d+|[\s_-]*(?:线路|盘|云盘|网盘|云|4k|高清|蓝光|原画))?$',
  caseSensitive: false,
);
final RegExp _kPan115HintRe = RegExp(
  r'(?:^|[^a-z])pan[-_]?115(?:[^0-9]|$)|(?:^|[^0-9])115(?:网盘|云盘|盘|线路|分享|资源|pan|cdn)',
  caseSensitive: false,
);
final RegExp _kPan115ShortLineRe = RegExp(
  r'^(?:#\d+\s*)?115(?:[\s#_-]*\d+|[\s_-]*(?:4k|hd|uhd|蓝光|原画|高清|线路|盘|云盘|网盘))?$',
  caseSensitive: false,
);
final RegExp _kPan123HintRe = RegExp(
  r'(?:^|[^a-z])pan[-_]?123(?:[^0-9]|$)|(?:^|[^0-9])123(?:云盘|网盘|盘|线路|分享|资源|pan)',
  caseSensitive: false,
);
final RegExp _kPan123ShortLineRe = RegExp(
  r'^(?:#\d+\s*)?123(?:[\s#_-]*\d+|[\s_-]*(?:4k|hd|uhd|蓝光|原画|高清|线路|盘|云盘|网盘))?$',
  caseSensitive: false,
);

String? panLabelFromText(String? text) {
  final trimmed = text?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  if (trimmed.contains('夸克') || _kQuarkWordRe.hasMatch(lower)) return '夸克';
  if (trimmed.contains('百度') || _kBaiduWordRe.hasMatch(lower)) return '百度';
  if (trimmed.contains('阿里') || _kAliWordRe.hasMatch(lower)) return '阿里';
  if (trimmed.contains('UC网盘') ||
      trimmed.contains('UC云盘') ||
      trimmed.contains('uc网盘') ||
      trimmed.contains('uc云盘') ||
      _kUcWordRe.hasMatch(lower)) {
    return 'UC';
  }
  if (trimmed.contains('迅雷') || _kXunleiWordRe.hasMatch(lower)) return '迅雷';
  if (trimmed.contains('天翼') || _kTianyiWordRe.hasMatch(lower)) return '天翼';
  if (trimmed.contains('光鸭') || _kGuangyaWordRe.hasMatch(lower)) return '光鸭';
  if (trimmed.contains('移动云盘') ||
      trimmed.contains('移动网盘') ||
      trimmed.contains('移动盘') ||
      trimmed.contains('移动4K') ||
      trimmed.contains('移动4k') ||
      trimmed.contains('和彩云') ||
      trimmed.contains('彩云') ||
      trimmed.contains('139云盘') ||
      trimmed.contains('139网盘') ||
      _kYidongWordRe.hasMatch(lower) ||
      _kYidongShortLineRe.hasMatch(trimmed)) {
    return '移动';
  }
  if (_kPan115HintRe.hasMatch(trimmed) ||
      _kPan115ShortLineRe.hasMatch(trimmed)) {
    return '115';
  }
  if (_kPan123HintRe.hasMatch(trimmed) ||
      _kPan123ShortLineRe.hasMatch(trimmed)) {
    return '123';
  }
  return null;
}

String? _opaquePanLabelForEpisode(String providerId, String episodeId) {
  final direct = opaqueFilePanLabel(providerId, episodeId);
  if (direct != null) return direct;
  final trimmed = episodeId.trim();
  if (trimmed.startsWith('tvbox-line:')) return null;
  final idx = trimmed.indexOf('::');
  if (idx <= 0 || idx + 2 >= trimmed.length) return null;
  final child = trimmed.substring(0, idx);
  final rest = trimmed.substring(idx + 2);
  if (providerId == 'tvbox_agg' || providerId == child) {
    return opaqueFilePanLabel(child, rest);
  }
  return null;
}

String? episodePanLabel({
  required String providerId,
  required Episode episode,
}) {
  final fromLine = linePanLabel(episode.id);
  if (fromLine != null) return fromLine;
  final rawUrl = episode.url?.trim() ?? '';
  if (rawUrl.isNotEmpty) {
    final fromUrl = linePanLabel(rawUrl);
    if (fromUrl != null) return fromUrl;
  }
  final fromOpaque = _opaquePanLabelForEpisode(providerId, episode.id);
  if (fromOpaque != null) return fromOpaque;
  final fromFlag = panLabelFromText(episode.flag);
  if (fromFlag != null) return fromFlag;
  return panLabelFromText(episode.title);
}

String panDisplayTitle(String label) => switch (label) {
  '网盘' => '网盘源',
  '移动' || '阿里' || '天翼' || '光鸭' || '迅雷' => '$label云盘',
  _ => '$label网盘',
};

String canonicalPanKind(String? labelOrKind) {
  final trimmed = labelOrKind?.trim() ?? '';
  if (trimmed.isEmpty || trimmed == '网盘' || trimmed == '网盘源') {
    return 'generic';
  }
  switch (trimmed.toLowerCase()) {
    case 'quark':
    case '夸克':
      return 'quark';
    case 'baidu':
    case '百度':
      return 'baidu';
    case 'aliyun':
    case 'alipan':
    case 'ali':
    case '阿里':
      return 'aliyun';
    case 'uc':
      return 'uc';
    case 'xunlei':
    case '迅雷':
      return 'xunlei';
    case '115':
      return '115';
    case '123':
      return '123';
    case 'tianyi':
    case 'cloud189':
    case '天翼':
      return 'tianyi';
    case 'yidong':
    case 'yidong4k':
    case 'caiyun':
    case '移动':
      return 'yidong';
    case 'guangya':
    case '光鸭':
      return 'guangya';
  }
  final inferred = panLabelFromText(trimmed);
  if (inferred == null) return 'generic';
  return canonicalPanKind(inferred);
}

class _PanBrandSpec {
  const _PanBrandSpec({
    required this.lightBg,
    required this.darkBg,
    required this.lightText,
    required this.darkText,
    this.glyph,
  });

  final Color lightBg;
  final Color darkBg;
  final Color lightText;
  final Color darkText;
  final String? glyph;
}

const Map<String, _PanBrandSpec> _kPanBrandSpecs = <String, _PanBrandSpec>{
  'quark': _PanBrandSpec(
    lightBg: Color(0xFF3B6CFF),
    darkBg: Color(0xFF5580FF),
    lightText: Color(0xFF2652D9),
    darkText: Color(0xFF8FB0FF),
  ),
  'baidu': _PanBrandSpec(
    lightBg: Color(0xFF2E6CF6),
    darkBg: Color(0xFF4780FF),
    lightText: Color(0xFF1D52CC),
    darkText: Color(0xFF89AEFF),
  ),
  'aliyun': _PanBrandSpec(
    lightBg: Color(0xFF6366F1),
    darkBg: Color(0xFF7B7EF8),
    lightText: Color(0xFF4F46E5),
    darkText: Color(0xFFA5B4FC),
  ),
  'uc': _PanBrandSpec(
    lightBg: Color(0xFFF97316),
    darkBg: Color(0xFFFB8736),
    lightText: Color(0xFFC2410C),
    darkText: Color(0xFFFDBA74),
    glyph: 'UC',
  ),
  'xunlei': _PanBrandSpec(
    lightBg: Color(0xFF0284C7),
    darkBg: Color(0xFF199BDE),
    lightText: Color(0xFF0369A1),
    darkText: Color(0xFF7DD3FC),
  ),
  '115': _PanBrandSpec(
    lightBg: Color(0xFF2563EB),
    darkBg: Color(0xFF3D76F5),
    lightText: Color(0xFF1D4ED8),
    darkText: Color(0xFF93C5FD),
    glyph: '115',
  ),
  '123': _PanBrandSpec(
    lightBg: Color(0xFF0EA5E9),
    darkBg: Color(0xFF29B5F5),
    lightText: Color(0xFF0369A1),
    darkText: Color(0xFF7DD3FC),
    glyph: '123',
  ),
  'tianyi': _PanBrandSpec(
    lightBg: Color(0xFF1D4ED8),
    darkBg: Color(0xFF3A67EA),
    lightText: Color(0xFF1E40AF),
    darkText: Color(0xFF93B4FF),
    glyph: '翼',
  ),
  'yidong': _PanBrandSpec(
    lightBg: Color(0xFF0085D0),
    darkBg: Color(0xFF1B9BE3),
    lightText: Color(0xFF00649E),
    darkText: Color(0xFF7DD3FC),
    glyph: '移',
  ),
  'guangya': _PanBrandSpec(
    lightBg: Color(0xFFD97706),
    darkBg: Color(0xFFE88B1A),
    lightText: Color(0xFFB45309),
    darkText: Color(0xFFFCD34D),
    glyph: '鸭',
  ),
};

Color panBrandColor(
  String? labelOrKind, {
  Brightness brightness = Brightness.light,
}) {
  final spec = _kPanBrandSpecs[canonicalPanKind(labelOrKind)];
  if (spec == null) {
    return brightness == Brightness.dark
        ? const Color(0xFF9DBFFF)
        : const Color(0xFF3B6CFF);
  }
  return brightness == Brightness.dark ? spec.darkBg : spec.lightBg;
}

class PanDriveIcon extends StatelessWidget {
  const PanDriveIcon({
    super.key,
    required this.labelOrKind,
    this.size = 16,
    this.fallbackColor,
    this.bordered = false,
  });

  final String labelOrKind;
  final double size;
  final Color? fallbackColor;
  final bool bordered;

  String get canonicalKind => canonicalPanKind(labelOrKind);

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final kind = canonicalKind;
    final spec = _kPanBrandSpecs[kind];
    if (spec == null) {
      final tint = fallbackColor ??
          (dark
              ? const Color(0xff9dbfff)
              : Color.alphaBlend(const Color(0x1f000000), colors.primary));
      return Icon(AppIcons.cloud_outlined, size: size, color: tint);
    }
    final bg = dark ? spec.darkBg : spec.lightBg;
    final Widget inner;
    if (kind == 'xunlei') {
      inner = Icon(AppIcons.bolt, size: size * 0.76, color: Colors.white);
    } else {
      inner = CustomPaint(
        size: Size.square(size),
        painter: _PanDriveGlyphPainter(kind: kind, glyph: spec.glyph),
      );
    }
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(size * 0.27),
        border: bordered
            ? Border.all(
                color: Colors.white.withValues(alpha: 0.55),
                width: 0.9,
              )
            : null,
      ),
      child: inner,
    );
  }
}

class _PanDriveGlyphPainter extends CustomPainter {
  const _PanDriveGlyphPainter({required this.kind, this.glyph});

  final String kind;
  final String? glyph;

  @override
  void paint(Canvas canvas, Size size) {
    const fg = Colors.white;
    switch (kind) {
      case 'quark':
        _paintQuark(canvas, size, fg);
        return;
      case 'baidu':
        _paintBaidu(canvas, size, fg);
        return;
      case 'aliyun':
        _paintAliyun(canvas, size, fg);
        return;
      default:
        final text = glyph;
        if (text != null && text.isNotEmpty) {
          _paintGlyphText(canvas, size, text, fg);
        }
    }
  }

  void _paintQuark(Canvas canvas, Size size, Color fg) {
    final w = size.width;
    final h = size.height;
    final strokeW = math.max(1.4, w * 0.125);
    final stroke = Paint()
      ..color = fg
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeW
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;
    canvas.drawCircle(Offset(w * 0.47, h * 0.48), w * 0.25, stroke);
    canvas.drawLine(
      Offset(w * 0.60, h * 0.61),
      Offset(w * 0.78, h * 0.79),
      stroke,
    );
    final dot = Paint()
      ..color = fg
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    canvas.drawCircle(
      Offset(w * 0.76, h * 0.26),
      math.max(1.1, w * 0.075),
      dot,
    );
  }

  void _paintBaidu(Canvas canvas, Size size, Color fg) {
    final w = size.width;
    final h = size.height;
    final fill = Paint()
      ..color = fg
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    void drawToe(double cx, double cy, double rx, double ry, double angle) {
      canvas.save();
      canvas.translate(cx, cy);
      canvas.rotate(angle);
      canvas.drawOval(
        Rect.fromCenter(center: Offset.zero, width: rx * 2, height: ry * 2),
        fill,
      );
      canvas.restore();
    }

    drawToe(w * 0.24, h * 0.43, w * 0.075, h * 0.105, -0.26);
    drawToe(w * 0.41, h * 0.28, w * 0.080, h * 0.112, -0.09);
    drawToe(w * 0.59, h * 0.28, w * 0.080, h * 0.112, 0.09);
    drawToe(w * 0.76, h * 0.43, w * 0.075, h * 0.105, 0.26);

    final palm = Path()
      ..moveTo(w * 0.50, h * 0.45)
      ..cubicTo(w * 0.65, h * 0.45, w * 0.74, h * 0.59, w * 0.71, h * 0.71)
      ..cubicTo(w * 0.68, h * 0.80, w * 0.58, h * 0.78, w * 0.50, h * 0.76)
      ..cubicTo(w * 0.42, h * 0.78, w * 0.32, h * 0.80, w * 0.29, h * 0.71)
      ..cubicTo(w * 0.26, h * 0.59, w * 0.35, h * 0.45, w * 0.50, h * 0.45)
      ..close();
    canvas.drawPath(palm, fill);
  }

  void _paintAliyun(Canvas canvas, Size size, Color fg) {
    final w = size.width;
    final h = size.height;
    final strokeW = math.max(1.4, w * 0.125);
    final stroke = Paint()
      ..color = fg
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeW
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    final wing = Path()
      ..moveTo(w * 0.23, h * 0.72)
      ..lineTo(w * 0.50, h * 0.24)
      ..lineTo(w * 0.77, h * 0.72);
    canvas.drawPath(wing, stroke);
    canvas.drawLine(
      Offset(w * 0.35, h * 0.58),
      Offset(w * 0.65, h * 0.58),
      stroke,
    );
  }

  // Paint text directly onto the canvas so icon-only glyphs never duplicate
  // visible Text widgets inside SourcePanBadge or account cards.
  void _paintGlyphText(Canvas canvas, Size size, String text, Color fg) {
    final len = text.length;
    final baseFontSize = switch (len) {
      1 => size.height * 0.62,
      2 => size.height * 0.50,
      _ => size.height * 0.42,
    };
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: fg,
          fontSize: baseFontSize,
          fontWeight: FontWeight.w800,
          height: 1.0,
          letterSpacing: len >= 2 ? -0.4 : 0,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final maxW = size.width * (len >= 3 ? 0.90 : 0.86);
    final maxH = size.height * 0.84;
    final scale = math.min(
      1.0,
      math.min(
        tp.width > 0 ? maxW / tp.width : 1.0,
        tp.height > 0 ? maxH / tp.height : 1.0,
      ),
    );
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    if (scale < 1.0) {
      canvas.scale(scale);
    }
    tp.paint(canvas, Offset(-tp.width / 2, -tp.height / 2));
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _PanDriveGlyphPainter oldDelegate) =>
      oldDelegate.kind != kind || oldDelegate.glyph != glyph;
}

class SourcePanBadge extends StatelessWidget {
  const SourcePanBadge({
    super.key,
    required this.label,
    this.iconOnly = false,
    this.iconSize = 15,
  });

  final String label;
  final bool iconOnly;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final spec = _kPanBrandSpecs[canonicalPanKind(label)];
    final tint = spec != null
        ? (dark ? spec.darkText : spec.lightText)
        : (dark
            ? const Color(0xff9dbfff)
            : Color.alphaBlend(const Color(0x1f000000), colors.primary));
    final title = panDisplayTitle(label);
    final icon = PanDriveIcon(
      labelOrKind: label,
      size: iconSize,
      fallbackColor: tint,
    );
    return ui.Tooltip(
      message: title,
      child: Semantics(
        label: title,
        excludeSemantics: true,
        child: iconOnly
            ? icon
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  icon,
                  const SizedBox(width: 3),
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

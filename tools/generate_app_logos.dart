import 'dart:io';
import 'dart:math' as math;

import 'package:image/image.dart' as img;

const _windowsSizes = [16, 24, 32, 48, 64, 128, 256];
const _macSizes = [16, 32, 64, 128, 256, 512, 1024];
const _logoNames = ['01-orbit', '03-current', '04-screen'];
const _assetLogoSize = 512;
const _iosIconSize = 1024;
const _androidDensities = {
  'mdpi': (launcher: 48, foreground: 108),
  'hdpi': (launcher: 72, foreground: 162),
  'xhdpi': (launcher: 96, foreground: 216),
  'xxhdpi': (launcher: 144, foreground: 324),
  'xxxhdpi': (launcher: 192, foreground: 432),
};
const _cornerRadiusRatio = .2237;
const _androidSafeZoneRatio = 72 / 108;
const _androidForegroundScaleRatio = 80 / 108;

img.Image _superellipseRgba(img.Image original, int size) {
  final artwork = img.copyResize(
    original,
    width: size,
    height: size,
    interpolation: img.Interpolation.cubic,
  ).convert(numChannels: 4);
  final radius = size * _cornerRadiusRatio;
  for (final pixel in artwork) {
    final x = math.min(pixel.x, size - 1 - pixel.x) + .5;
    final y = math.min(pixel.y, size - 1 - pixel.y) + .5;
    if (x < radius && y < radius) {
      final d = math.pow(radius - x, 2.5) + math.pow(radius - y, 2.5);
      pixel.a = (255 * (radius + .5 - math.pow(d, .4)).clamp(0, 1)).round();
    }
  }
  return artwork;
}

img.Image _circleRgba(img.Image original, int size) {
  final artwork = img.copyResize(
    original,
    width: size,
    height: size,
    interpolation: img.Interpolation.cubic,
  ).convert(numChannels: 4);
  final center = size / 2;
  final radius = size / 2;
  for (final pixel in artwork) {
    final dx = pixel.x + .5 - center;
    final dy = pixel.y + .5 - center;
    final distance = math.sqrt(dx * dx + dy * dy);
    if (distance > radius - .5) {
      pixel.a = (255 * (radius + .5 - distance).clamp(0, 1)).round();
    }
  }
  return artwork;
}

img.Image _desktopIcon(img.Image original, {required bool mac}) {
  const size = 1024;
  final side = mac ? 824 : 942;
  final inset = (size - side) ~/ 2;
  final artwork = _superellipseRgba(original, side);
  final canvas = img.Image(width: size, height: size, numChannels: 4);
  if (mac) {
    for (final pixel in artwork) {
      canvas.setPixelRgba(
        pixel.x + inset,
        pixel.y + inset + 10,
        0,
        0,
        0,
        (pixel.a * .21).round(),
      );
    }
    img.gaussianBlur(canvas, radius: 18);
  }
  return img.compositeImage(canvas, artwork, dstX: inset, dstY: inset);
}

img.Image _androidForeground(img.Image original, int size) {
  // Scale the emblem into the 72dp safe zone of the 108dp adaptive canvas and
  // feather the outer halo into the matching solid background layer.
  final foregroundScale = (size * _androidForegroundScaleRatio).round();
  final safeZone = size * _androidSafeZoneRatio;
  final inset = (size - foregroundScale) ~/ 2;
  final artwork = img.copyResize(
    original,
    width: foregroundScale,
    height: foregroundScale,
    interpolation: img.Interpolation.cubic,
  ).convert(numChannels: 4);
  final fadeStart = safeZone * .5;
  final fadeEnd = foregroundScale * .5;
  final center = foregroundScale / 2;
  for (final pixel in artwork) {
    final dx = pixel.x + .5 - center;
    final dy = pixel.y + .5 - center;
    final distance = math.sqrt(dx * dx + dy * dy);
    if (distance > fadeStart) {
      final t = ((fadeEnd - distance) / (fadeEnd - fadeStart)).clamp(0.0, 1.0);
      pixel.a = (255 * t * t * (3 - 2 * t)).round();
    }
  }
  final canvas = img.Image(
    width: size,
    height: size,
    numChannels: 4,
  );
  return img.compositeImage(canvas, artwork, dstX: inset, dstY: inset);
}

String _sampleCornerHex(img.Image original) {
  final corners = [
    original.getPixel(0, 0),
    original.getPixel(original.width - 1, 0),
    original.getPixel(0, original.height - 1),
    original.getPixel(original.width - 1, original.height - 1),
  ];
  int averageChannel(num Function(img.Pixel) read) =>
      (corners.map(read).reduce((a, b) => a + b) / corners.length).round();
  String hex(int value) => value.toRadixString(16).padLeft(2, '0').toUpperCase();
  final r = averageChannel((p) => p.r);
  final g = averageChannel((p) => p.g);
  final b = averageChannel((p) => p.b);
  return '#${hex(r)}${hex(g)}${hex(b)}';
}

void _writeFile(String path, String content) {
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(content);
}

void _writeAndroidResources(img.Image original) {
  const androidRes = 'android/app/src/main/res';
  final backgroundHex = _sampleCornerHex(original);
  _writeFile(
    '$androidRes/values/ic_launcher_background.xml',
    '<?xml version="1.0" encoding="utf-8"?>\n'
        '<resources>\n'
        '    <color name="ic_launcher_background">$backgroundHex</color>\n'
        '</resources>\n',
  );
  const adaptiveIconXml =
      '<?xml version="1.0" encoding="utf-8"?>\n'
      '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
      '    <background android:drawable="@color/ic_launcher_background" />\n'
      '    <foreground android:drawable="@mipmap/ic_launcher_foreground" />\n'
      '</adaptive-icon>\n';
  _writeFile('$androidRes/mipmap-anydpi-v26/ic_launcher.xml', adaptiveIconXml);
  _writeFile(
    '$androidRes/mipmap-anydpi-v26/ic_launcher_round.xml',
    adaptiveIconXml,
  );

  for (final entry in _androidDensities.entries) {
    final dir = '$androidRes/mipmap-${entry.key}';
    Directory(dir).createSync(recursive: true);
    File('$dir/ic_launcher.png').writeAsBytesSync(
      img.encodePng(_superellipseRgba(original, entry.value.launcher)),
    );
    File('$dir/ic_launcher_round.png').writeAsBytesSync(
      img.encodePng(_circleRgba(original, entry.value.launcher)),
    );
    File('$dir/ic_launcher_foreground.png').writeAsBytesSync(
      img.encodePng(_androidForeground(original, entry.value.foreground)),
    );
  }
}

img.Image _scale(img.Image source, int size) => img.copyResize(
  source,
  width: size,
  height: size,
  interpolation: img.Interpolation.average,
);

void main() {
  const appIcons = 'macos/Runner/Assets.xcassets/AppIcon.appiconset';
  const iosIcon = 'ios/Runner/Assets.xcassets/AppIcon.appiconset/AppIcon.png';
  for (final name in _logoNames) {
    final path = 'assets/logos/$name';
    final master = File('tools/logo_masters/$name.png');
    final original = img.decodePng(master.readAsBytesSync())!;
    final assetLogo = _superellipseRgba(original, _assetLogoSize);
    File('$path.png').writeAsBytesSync(img.encodePng(assetLogo));

    final windows = _desktopIcon(original, mac: false);
    final ico = img.IcoEncoder().encodeImages([
      for (final size in _windowsSizes) _scale(windows, size),
    ]);
    File('$path.ico').writeAsBytesSync(ico);
    if (name != '01-orbit') continue;

    for (final output in [
      'windows/runner/resources/app_icon.ico',
      'installer/app_icon.ico',
      'assets/tray.ico',
    ]) {
      File(output).writeAsBytesSync(ico);
    }
    final mac = _desktopIcon(original, mac: true);
    for (final size in _macSizes) {
      File('$appIcons/app_icon_$size.png').writeAsBytesSync(
        img.encodePng(_scale(mac, size)),
      );
    }
    final ios = img.copyResize(
      original,
      width: _iosIconSize,
      height: _iosIconSize,
      interpolation: img.Interpolation.cubic,
    ).convert(numChannels: 3);
    File(iosIcon).writeAsBytesSync(img.encodePng(ios));
    _writeAndroidResources(original);
  }
}

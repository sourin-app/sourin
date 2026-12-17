import 'dart:io';
import 'dart:math' as math;

import 'package:image/image.dart' as img;

const _windowsSizes = [16, 24, 32, 48, 64, 128, 256];
const _macSizes = [16, 32, 64, 128, 256, 512, 1024];

img.Image _desktopIcon(img.Image original, {required bool mac}) {
  const size = 1024;
  final side = mac ? 824 : 942;
  final inset = (size - side) ~/ 2;
  final artwork = img.copyResize(
    original,
    width: side,
    height: side,
    interpolation: img.Interpolation.cubic,
  ).convert(numChannels: 4);
  final canvas = img.Image(width: size, height: size, numChannels: 4);
  final radius = side * .2237;
  // Blend a one-pixel edge at the continuous corners before reducing the icon.
  for (final pixel in artwork) {
    final x = math.min(pixel.x, side - 1 - pixel.x) + .5;
    final y = math.min(pixel.y, side - 1 - pixel.y) + .5;
    if (x < radius && y < radius) {
      final d = math.pow(radius - x, 2.5) + math.pow(radius - y, 2.5);
      pixel.a = (255 * (radius + .5 - math.pow(d, .4)).clamp(0, 1)).round();
    }
    if (mac) {
      canvas.setPixelRgba(pixel.x + inset, pixel.y + inset + 10, 0, 0, 0,
          (pixel.a * .21).round());
    }
  }
  if (mac) img.gaussianBlur(canvas, radius: 18);
  return img.compositeImage(canvas, artwork, dstX: inset, dstY: inset);
}

img.Image _scale(img.Image source, int size) => img.copyResize(
  source,
  width: size,
  height: size,
  interpolation: img.Interpolation.average,
);

void main() {
  const appIcons = 'macos/Runner/Assets.xcassets/AppIcon.appiconset';
  for (final name in ['01-orbit', '03-current', '04-screen']) {
    final path = 'assets/logos/$name';
    final original = img.decodePng(File('$path.png').readAsBytesSync())!;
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
  }
}

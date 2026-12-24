import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/app_logo.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/theme_page.dart';
import 'package:sourin_spike/ui/widgets/app_logo.dart';

void main() {
  void checkIcon(img.Image icon, int size) {
    expect((icon.width, icon.height, icon.numChannels), (size, size, 4));
    for (final x in [0, size - 1]) {
      for (final y in [0, size - 1]) {
        expect(icon.getPixel(x, y).a, 0, reason: '$size × $size ($x, $y)');
      }
    }
    expect(icon.getPixel(size ~/ 2, size ~/ 2).a, 255);
  }

  test('master logos preserve full-bleed RGB square originals', () {
    for (final style in AppLogoStyle.values) {
      final path = 'tools/logo_masters/${style.id}.png';
      final file = File(path);
      expect(file.existsSync(), isTrue, reason: path);
      final master = img.decodePng(file.readAsBytesSync())!;
      expect(master.numChannels, 3, reason: path);
      expect(master.width, master.height, reason: path);
      expect(master.width, greaterThanOrEqualTo(1024), reason: path);
    }
  });

  test('bundled asset PNG logos are 512x512 RGBA superellipses', () {
    for (final style in AppLogoStyle.values) {
      final path = style.imageAsset;
      final icon = img.decodePng(File(path).readAsBytesSync())!;
      checkIcon(icon, 512);
      expect(icon.getPixel(0, 256).a, 255, reason: '$path left edge');
      expect(icon.getPixel(256, 0).a, 255, reason: '$path top edge');
      expect(icon.getPixel(20, 20).a, 0, reason: '$path rounded corner');
    }
  });

  test('Windows executable, installer and tray share all rounded orbit sizes', () {
    final orbit = File(AppLogoStyle.orbit.windowsAsset).readAsBytesSync();
    for (final path in [
      'windows/runner/resources/app_icon.ico',
      'installer/app_icon.ico',
      'assets/tray.ico',
    ]) {
      expect(File(path).readAsBytesSync(), orderedEquals(orbit), reason: path);
    }
    const sizes = [16, 24, 32, 48, 64, 128, 256];
    for (final style in AppLogoStyle.values) {
      final decoder = img.IcoDecoder();
      final bytes = File(style.windowsAsset).readAsBytesSync();
      expect(decoder.startDecode(bytes)!.numFrames, sizes.length);
      for (final (i, size) in sizes.indexed) {
        final frame = decoder.decodeFrame(i)!;
        checkIcon(frame, size);
        final inset = size ~/ 16;
        expect(
          frame.getPixel(inset, inset).a,
          lessThan(frame.getPixel(inset, size ~/ 2).a),
          reason: '$style at $size px',
        );
      }
    }
  });

  test('macOS icons keep rounded corners, optical inset and shadow', () {
    const directory = 'macos/Runner/Assets.xcassets/AppIcon.appiconset';
    for (final size in [16, 32, 64, 128, 256, 512, 1024]) {
      final bytes = File('$directory/app_icon_$size.png').readAsBytesSync();
      final icon = img.decodePng(bytes)!;
      checkIcon(icon, size);
      if (size == 1024) {
        expect(icon.getPixel(100, 100).a, 0);
        expect(icon.getPixel(100, 512).a, 255);
        expect(icon.getPixel(512, 930).a, inInclusiveRange(1, 100));
      }
    }
  });

  test('iOS AppIcon retains 1024x1024 opaque 3-channel RGB', () {
    const ios = 'ios/Runner/Assets.xcassets/AppIcon.appiconset/AppIcon.png';
    final icon = img.decodePng(File(ios).readAsBytesSync())!;
    expect((icon.width, icon.height, icon.numChannels), (1024, 1024, 3));
  });

  test('Android adaptive icon resources and rounded fallbacks are valid', () {
    const android = 'android/app/src/main/res';
    final manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    expect(manifest, contains('android:icon="@mipmap/ic_launcher"'));
    expect(manifest, contains('android:roundIcon="@mipmap/ic_launcher_round"'));

    final bgXml = File('$android/values/ic_launcher_background.xml')
        .readAsStringSync();
    expect(
      bgXml,
      matches(RegExp(r'<color name="ic_launcher_background">#[0-9A-F]{6}</color>')),
    );

    for (final name in ['ic_launcher.xml', 'ic_launcher_round.xml']) {
      final xml = File('$android/mipmap-anydpi-v26/$name').readAsStringSync();
      expect(xml, contains('<adaptive-icon'));
      expect(xml, contains('@color/ic_launcher_background'));
      expect(xml, contains('@mipmap/ic_launcher_foreground'));
    }

    const densities = {
      'mdpi': (launcher: 48, foreground: 108),
      'hdpi': (launcher: 72, foreground: 162),
      'xhdpi': (launcher: 96, foreground: 216),
      'xxhdpi': (launcher: 144, foreground: 324),
      'xxxhdpi': (launcher: 192, foreground: 432),
    };
    for (final entry in densities.entries) {
      final dir = '$android/mipmap-${entry.key}';
      final launcher = img.decodePng(
        File('$dir/ic_launcher.png').readAsBytesSync(),
      )!;
      checkIcon(launcher, entry.value.launcher);
      expect(
        launcher.getPixel(0, entry.value.launcher ~/ 2).a,
        255,
        reason: '$dir/ic_launcher.png mid-edge',
      );

      final round = img.decodePng(
        File('$dir/ic_launcher_round.png').readAsBytesSync(),
      )!;
      checkIcon(round, entry.value.launcher);
      final circleProbe = (entry.value.launcher * .12).floor();
      expect(
        launcher.getPixel(circleProbe, circleProbe).a,
        255,
        reason: '$dir/ic_launcher.png superellipse interior',
      );
      expect(
        round.getPixel(circleProbe, circleProbe).a,
        0,
        reason: '$dir/ic_launcher_round.png circular cutout',
      );

      final foreground = img.decodePng(
        File('$dir/ic_launcher_foreground.png').readAsBytesSync(),
      )!;
      checkIcon(foreground, entry.value.foreground);
    }
  });

  setUp(() {
    UiPrefs.debugResetForTest();
    AppLogoPreference.load();
  });
  tearDown(() {
    UiPrefs.debugResetForTest();
    AppLogoPreference.load();
  });

  testWidgets('appearance selection updates rendered logo and survives reload', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('sourin-logo-');
    addTearDown(() => dir.deleteSync(recursive: true));
    await tester.runAsync(() => UiPrefs.load(dir.path));
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final theme = AppTheme.themeFor(Brightness.light);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (context, child) => AppThemeHost(data: theme, child: child!),
        home: const Scaffold(
          body: Column(
            children: [
              AppLogo(),
              Expanded(child: ThemeSettingsPage()),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    String renderedAsset() =>
        (tester
                    .widget<Image>(
                      find.descendant(
                        of: find.byType(AppLogo),
                        matching: find.byType(Image),
                      ),
                    )
                    .image
                as AssetImage)
            .assetName;
    expect(renderedAsset(), 'assets/logos/01-orbit.png');
    expect(find.descendant(of: find.byType(AppLogoImage),
        matching: find.byType(ClipRSuperellipse)),
        findsNWidgets(1 + AppLogoStyle.values.length));
    for (final id in ['03-current', '04-screen', '01-orbit']) {
      await tester.tap(find.byKey(ValueKey('app-logo-$id')));
      // Flush before fake time advances the debounce into an async disk write.
      await tester.runAsync(() => UiPrefs.flush());
      await tester.pumpAndSettle();
      expect(renderedAsset(), 'assets/logos/$id.png');
      await tester.runAsync(() async {
        final stored = jsonDecode(
          await File('${dir.path}/ui-prefs.json').readAsString(),
        );
        expect(stored['dsh.appearance.logo'], id);
        UiPrefs.debugResetForTest();
        AppLogoPreference.load();
        await UiPrefs.load(dir.path);
        AppLogoPreference.load();
      });
      await tester.pumpAndSettle();
      expect(renderedAsset(), 'assets/logos/$id.png');
    }
    expect(tester.takeException(), isNull);
  });

  test('unknown saved logo falls back to the approved default', () {
    UiPrefs.debugResetForTest({'dsh.appearance.logo': 'removed-logo'});
    AppLogoPreference.load();
    expect(AppLogoPreference.current.value, AppLogoStyle.orbit);
  });
}

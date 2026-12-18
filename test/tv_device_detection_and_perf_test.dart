import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/widgets/cover_image.dart';

Future<BuildContext> _ctxWithDpr(WidgetTester tester, double dpr) async {
  late BuildContext captured;
  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(devicePixelRatio: dpr),
      child: Builder(
        builder: (BuildContext context) {
          captured = context;
          return const SizedBox.shrink();
        },
      ),
    ),
  );
  return captured;
}

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    Device.overrideKind(null);
  });

  tearDown(() {
    Device.overrideKind(null);
    UiPrefs.debugResetForTest();
  });

  group('resolveAndroidDeviceKind 国产盒子/投影仪与手机特征矩阵', () {
    test('仅 uiModeTelevision=true（国产盒子/投影仪不报 leanback 但声明 TV UI 模式）判为 TV', () {
      expect(
        resolveAndroidDeviceKind(
          leanback: false,
          touchscreen: true,
          uiModeTelevision: true,
        ),
        DeviceKind.tv,
      );
    });

    test('仅 television=true（旧版 FEATURE_TELEVISION）判为 TV', () {
      expect(
        resolveAndroidDeviceKind(
          leanback: false,
          touchscreen: true,
          television: true,
        ),
        DeviceKind.tv,
      );
    });

    test('仅 leanbackOnly=true 判为 TV', () {
      expect(
        resolveAndroidDeviceKind(
          leanback: false,
          touchscreen: true,
          leanbackOnly: true,
        ),
        DeviceKind.tv,
      );
    });

    test('仅 leanback=true（含带触控副屏或虚报 touchscreen 的 TV 设备）判为 TV', () {
      expect(
        resolveAndroidDeviceKind(
          leanback: true,
          touchscreen: true,
        ),
        DeviceKind.tv,
      );
    });

    test('无触摸屏（touchscreen=false，即使未声明任何 TV feature）判为 TV', () {
      expect(
        resolveAndroidDeviceKind(
          leanback: false,
          touchscreen: false,
        ),
        DeviceKind.tv,
      );
    });

    test('正常手机/平板（有触摸屏且无任何 TV 特征）判为 touchOnly', () {
      expect(
        resolveAndroidDeviceKind(
          leanback: false,
          touchscreen: true,
          uiModeTelevision: false,
          television: false,
          leanbackOnly: false,
        ),
        DeviceKind.touchOnly,
      );
    });
  });

  group('UiPrefs.uiMode 与 Device.applyUserUiMode / kindNotifier', () {
    test('UiPrefs.uiMode 读写、默认值、非法值兜底与磁盘持久化', () async {
      final dir = Directory.systemTemp.createTempSync('sourin-ui-mode-');
      addTearDown(() => dir.deleteSync(recursive: true));

      await UiPrefs.load(dir.path);
      expect(UiPrefs.uiMode, 'auto');
      expect(UiPrefs.get(UiPrefs.uiModeKey), isNull);

      UiPrefs.setUiMode('tv');
      expect(UiPrefs.uiMode, 'tv');
      expect(UiPrefs.get(UiPrefs.uiModeKey), 'tv');
      await UiPrefs.flush();

      UiPrefs.debugResetForTest();
      await UiPrefs.load(dir.path);
      expect(UiPrefs.uiMode, 'tv');

      UiPrefs.setUiMode('touch');
      expect(UiPrefs.uiMode, 'touch');
      expect(UiPrefs.get(UiPrefs.uiModeKey), 'touch');

      // 切回 auto 时清除持久化键，不留垃圾键
      UiPrefs.setUiMode('auto');
      expect(UiPrefs.uiMode, 'auto');
      expect(UiPrefs.get(UiPrefs.uiModeKey), isNull);

      // 非法值回落到 auto 且不持久化脏值
      UiPrefs.setUiMode('invalid_mode');
      expect(UiPrefs.uiMode, 'auto');
      expect(UiPrefs.get(UiPrefs.uiModeKey), isNull);

      UiPrefs.debugResetForTest({UiPrefs.uiModeKey: 'corrupted'});
      expect(UiPrefs.uiMode, 'auto');
    });

    test('移动端下 applyUserUiMode 切换模式并触发 kindNotifier 通知', () {
      Device.debugSetDetectedKindForTest(DeviceKind.touchOnly);
      final observed = <DeviceKind>[];
      void listener() => observed.add(Device.kindNotifier.value);
      Device.kindNotifier.addListener(listener);
      addTearDown(() => Device.kindNotifier.removeListener(listener));

      expect(Device.kind, DeviceKind.touchOnly);
      expect(Device.kindNotifier.value, DeviceKind.touchOnly);

      Device.applyUserUiMode(UiModePreference.tv);
      expect(Device.kind, DeviceKind.tv);
      expect(Device.isTv, isTrue);
      expect(Device.kindNotifier.value, DeviceKind.tv);
      expect(UiPrefs.uiMode, 'tv');
      expect(observed, [DeviceKind.tv]);

      // 重复设置同一模式不重复通知
      Device.applyUserUiMode(UiModePreference.tv);
      expect(observed, [DeviceKind.tv]);

      Device.applyUserUiMode(UiModePreference.touch);
      expect(Device.kind, DeviceKind.touchOnly);
      expect(Device.isTouchOnly, isTrue);
      expect(Device.kindNotifier.value, DeviceKind.touchOnly);
      expect(UiPrefs.uiMode, 'touch');
      expect(observed, [DeviceKind.tv, DeviceKind.touchOnly]);

      // 原生探测为 TV 时，touch 兜底可强制切回触屏，auto 恢复为 TV
      Device.debugSetDetectedKindForTest(DeviceKind.tv);
      expect(Device.kind, DeviceKind.touchOnly);
      Device.applyUserUiMode(UiModePreference.auto);
      expect(Device.kind, DeviceKind.tv);
      expect(UiPrefs.get(UiPrefs.uiModeKey), isNull);
      expect(observed, [DeviceKind.tv, DeviceKind.touchOnly, DeviceKind.tv]);
    });

    test('桌面平台优先保持 desktop，仅在显式选择 tv 时切换为 tv', () async {
      Device.debugSetDetectedKindForTest(DeviceKind.desktop);
      expect(Device.kind, DeviceKind.desktop);

      Device.applyUserUiMode(UiModePreference.touch);
      expect(Device.kind, DeviceKind.desktop);
      expect(Device.isDesktop, isTrue);

      Device.applyUserUiMode(UiModePreference.tv);
      expect(Device.kind, DeviceKind.tv);
      expect(Device.isTv, isTrue);

      Device.applyUserUiMode(UiModePreference.auto);
      expect(Device.kind, DeviceKind.desktop);

      // Device.init 合并已加载的 UiPrefs.uiMode
      Device.overrideKind(null);
      UiPrefs.debugResetForTest({UiPrefs.uiModeKey: 'tv'});
      await Device.init();
      expect(Device.kind, DeviceKind.tv);
      expect(Device.kindNotifier.value, DeviceKind.tv);

      // overrideKind 兼容既有测试并同步 notifier，传 null 清除覆写状态
      Device.overrideKind(DeviceKind.touchOnly);
      expect(Device.kind, DeviceKind.touchOnly);
      expect(Device.kindNotifier.value, DeviceKind.touchOnly);
      Device.overrideKind(null);
      expect(Device.userUiMode, UiModePreference.auto);
    });
  });

  group('cover_image TV 低配盒子解码上限控制', () {
    testWidgets('TV 模式下 coverDecodeWidth 与 coverDecodeHeightFor 受控于上限', (
      WidgetTester tester,
    ) async {
      Device.overrideKind(DeviceKind.tv);
      final ctx1 = await _ctxWithDpr(tester, 1.0);
      expect(coverDecodeWidth(ctx1, 200), 200);
      expect(coverDecodeWidth(ctx1, 600), kTvCoverDecodeMaxWidthPx);
      expect(coverDecodeWidth(ctx1, double.infinity), kTvCoverDecodeMaxWidthPx);

      final ctx2 = await _ctxWithDpr(tester, 2.0);
      expect(coverDecodeWidth(ctx2, 300), kTvCoverDecodeMaxWidthPx);
      expect(
        coverDecodeHeightFor(ctx2, layoutWidth: 300, layoutHeight: 450),
        kTvCoverDecodeMaxHeightPx,
      );
      expect(
        coverDecodeHeightFor(ctx2, layoutWidth: 160, layoutHeight: 240),
        480,
      );
      expect(
        coverDecodeHeightFor(
          ctx2,
          layoutWidth: 300,
          layoutHeight: 2000,
        ),
        kTvCoverDecodeMaxHeightPx,
      );
      // 非有限高度按既有契约回退到 coverDecodeWidth（在 TV 下受控于宽度上限）
      expect(
        coverDecodeHeightFor(
          ctx2,
          layoutWidth: 300,
          layoutHeight: double.infinity,
        ),
        kTvCoverDecodeMaxWidthPx,
      );

      final imgWidget = coverImage(
        ctx2,
        url: 'https://example.invalid/poster.jpg',
        layoutWidth: 800,
      );
      final resized = imgWidget.image as ResizeImage;
      expect(resized.width, kTvCoverDecodeMaxWidthPx);
      expect(resized.height, isNull);
    });

    testWidgets('非 TV 模式保持原值与 4096 物理像素上限', (WidgetTester tester) async {
      for (final kind in const [DeviceKind.touchOnly, DeviceKind.desktop]) {
        Device.overrideKind(kind);
        final ctx2 = await _ctxWithDpr(tester, 2.0);
        expect(coverDecodeWidth(ctx2, 300), 600);
        expect(coverDecodeWidth(ctx2, 1000), 2000);
        expect(coverDecodeWidth(ctx2, 3000), kCoverDecodeMaxPx);
        expect(
          coverDecodeHeightFor(ctx2, layoutWidth: 300, layoutHeight: 450),
          900,
        );
        expect(
          coverDecodeHeightFor(ctx2, layoutWidth: 1000, layoutHeight: 3000),
          kCoverDecodeMaxPx,
        );
      }
    });
  });

  group('Android TV Banner、Manifest 与 MainActivity 静态门禁', () {
    test('tv_banner.png 存在且真实 PNG 头尺寸为 320×180', () {
      const path = 'android/app/src/main/res/drawable-xhdpi/tv_banner.png';
      final file = File(path);
      expect(file.existsSync(), isTrue, reason: '缺少 $path');

      final bytes = file.readAsBytesSync();
      expect(bytes.length, greaterThan(24));
      // 校验 PNG 魔数 + IHDR 块中的宽高大端 uint32
      expect(
        bytes.sublist(0, 8),
        orderedEquals(const [137, 80, 78, 71, 13, 10, 26, 10]),
      );
      expect(String.fromCharCodes(bytes.sublist(12, 16)), 'IHDR');
      final header = ByteData.sublistView(bytes, 16, 24);
      expect(header.getUint32(0, Endian.big), 320);
      expect(header.getUint32(4, Endian.big), 180);

      final decoded = img.decodePng(bytes);
      expect(decoded, isNotNull);
      expect((decoded!.width, decoded.height), (320, 180));
    });

    test('AndroidManifest.xml 引用 @drawable/tv_banner 且保留双 launcher 与图标声明', () {
      final manifest = File('android/app/src/main/AndroidManifest.xml')
          .readAsStringSync();
      expect(manifest, contains('android:banner="@drawable/tv_banner"'));
      expect(manifest, contains('android:icon="@mipmap/ic_launcher"'));
      expect(manifest, contains('android:roundIcon="@mipmap/ic_launcher_round"'));
      expect(
        manifest,
        contains('android:name="android.intent.category.LAUNCHER"'),
      );
      expect(
        manifest,
        contains('android:name="android.intent.category.LEANBACK_LAUNCHER"'),
      );
    });

    test('MainActivity.kt 暴露 uiModeTelevision / dpad 并保护 TV 键码与 onCreate 判断', () {
      final kt = File(
        'android/app/src/main/kotlin/app/sourin/sourin_spike/MainActivity.kt',
      ).readAsStringSync();
      expect(kt, contains('"uiModeTelevision"'));
      expect(kt, contains('UI_MODE_TYPE_TELEVISION'));
      expect(kt, contains('"dpad"'));
      expect(kt, contains('NAVIGATION_DPAD'));
      expect(kt, contains('KEYCODE_DPAD_CENTER'));
      expect(kt, contains('KEYCODE_MENU'));
      expect(kt, contains('KEYCODE_CHANNEL_UP'));
      expect(kt, contains('KEYCODE_CHANNEL_DOWN'));
      expect(kt, contains('KEYCODE_MEDIA_PLAY_PAUSE'));
    });
  });
}

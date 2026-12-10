import 'dart:io';
import 'dart:ui' as rendering;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/source_discovery_page.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';

void main() {
  final output = Platform.environment['SOURIN_FEEDBACK_VISUAL_DIR'];
  setUpAll(() async {
    if (output == null) return;
    final loader = FontLoader('Microsoft YaHei UI');
    loader.addFont(Future.value(ByteData.sublistView(
      File('C:/Windows/Fonts/msyh.ttc').readAsBytesSync())));
    await loader.load();
    final icons = FontLoader('MaterialIcons');
    icons.addFont(Future.value(ByteData.sublistView(
      File('build/unit_test_assets/fonts/MaterialIcons-Regular.otf').readAsBytesSync())));
    await icons.load();
  });

  for (final size in [const Size(900, 700), const Size(360, 640)]) {
    testWidgets('subscription and discovery controls fit ${size.width.toInt()}px', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      Device.overrideKind(size.width < 600 ? DeviceKind.touchOnly : DeviceKind.desktop);
      SourceDiscoveryService.current.value = null;
      final boundary = GlobalKey();
      SourinCore.debugCallAsyncTransport = (command, _) async => switch (command) {
        'list_providers' => [
          for (final id in ['vod', 'live']) {
            'id':id, 'name':id == 'vod' ? '原盘 4K' : '体育直播', 'kind':'tvbox', 'enabled':true,
            'capabilities':{'vod':id == 'vod', 'live':id == 'live'},
          },
        ],
        'source_catalog_get' => {
          'origins':[{'id':'reference', 'name':'我的聚合订阅', 'kind':'tvbox',
            'primaryUrl':'https://fixture.invalid/config', 'providerIds':['vod', 'live']}],
          'groups':<dynamic>[],
        },
        'source_discovery_status' => {
          'candidates':[for (var i = 0; i < 12; i++) {
            'id':'candidate-$i', 'name':'订阅候选 ${i + 1}', 'repository':'fixture/sources',
            'status':'unsupported', 'message':'这是 CSP 源，需通过完整 TVBox 订阅导入其配置；自动发现目前只校验采集接口',
          }],
        },
        _ => throw StateError('Unexpected command: $command'),
      };
      addTearDown(() {
        SourinCore.debugCallAsyncTransport = null;
        SourceDiscoveryService.current.value = null;
        debugDefaultTargetPlatformOverride = null;
        Device.overrideKind(null);
        tester.view.reset();
      });
      final theme = AppTheme.themeFor(Brightness.light);
      Future<void> mount(Widget page) async {
        await tester.pumpWidget(RepaintBoundary(key:boundary, child:MaterialApp(key:UniqueKey(),
          theme:theme, builder:(_, child) => AppThemeHost(data:theme, child:child!), home:page)));
        await tester.pumpAndSettle();
      }
      Future<void> capture(String name) async {
        expect(tester.takeException(), isNull);
        if (output == null) return;
        await tester.runAsync(() async {
          final image = await (boundary.currentContext!.findRenderObject() as RenderRepaintBoundary).toImage();
          final bytes = await image.toByteData(format:rendering.ImageByteFormat.png);
          await Directory(output).create(recursive:true);
          await File('$output/$name-${size.width.toInt()}.png').writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }
      await mount(SourceManagerPage(onSourcesChanged:() {}, onImportTvbox:() async {},
        onPasteJs:() async {}, onEditProvider:(_) async {}, onConfigureProvider:(_) async {}, onRemoveProvider:(_) async {}));
      final edit = find.byKey(const ValueKey('subscription-edit-reference'));
      await tester.ensureVisible(edit);
      await tester.pumpAndSettle();
      expect(edit.hitTestable(), findsOneWidget);
      await capture('subscriptions');
      await tester.tap(edit);
      await tester.pumpAndSettle();
      expect(find.byType(SourceAddressDialog), findsOneWidget);
      await capture('subscription-address');
      await mount(const SizedBox.shrink());
      await mount(const SourceDiscoveryPage());
      final counts = find.text('通过 0 · 类型不支持 12 · 校验失败 0');
      await tester.ensureVisible(counts);
      await tester.pumpAndSettle();
      expect(counts.hitTestable(), findsOneWidget);
      await capture('discovery');
      await mount(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    });
  }
}

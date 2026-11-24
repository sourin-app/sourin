import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';

Future<BuildContext> host(
  WidgetTester tester, {
  Brightness brightness = Brightness.light,
}) async {
  late BuildContext page;
  final theme = AppTheme.themeFor(brightness);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      themeAnimationDuration: Duration.zero,
      builder: (_, child) => AppThemeHost(
        data: theme,
        child: ToastHost(child: child!),
      ),
      home: Builder(
        builder: (context) {
          page = context;
          return const SizedBox.expand();
        },
      ),
    ),
  );
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
  });
  return page;
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets(
      'short Miuix toast hugs content with a real semantic icon in ' +
          brightness.name,
      (tester) async {
        final context = await host(tester, brightness: brightness);
        showAppToast(context, '已收藏', style: okToastStyle());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 180));
        expect(find.byType(miuix.MiuixSnackbar), findsOneWidget);
        expect(find.byIcon(AppIcons.check_circle_outline), findsOneWidget);
        expect(
          tester.getSize(find.byType(miuix.MiuixSnackbar)).width,
          lessThan(360),
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'duplicate messages retain one card and renew its real lifetime',
    (tester) async {
      final context = await host(tester);
      showAppToast(context, '本次刷新失败', style: errToastStyle());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1500));
      showAppToast(context, '本次刷新失败', style: errToastStyle());
      await tester.pump();
      expect(find.byType(miuix.MiuixSnackbar), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1400));
      expect(find.text('本次刷新失败'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1400));
      expect(find.byType(miuix.MiuixSnackbar), findsNothing);
    },
  );

  testWidgets(
    'toast reuses error privacy sanitizer before native text and semantics',
    (tester) async {
      final context = await host(tester);
      showAppToast(
        context,
        'SourinCoreException(other): HTTP 403 https://fixture.invalid/play?token=private-fixture',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      final snackbar = tester.widget<miuix.MiuixSnackbar>(
        find.byType(miuix.MiuixSnackbar),
      );
      expect(snackbar.data.visuals.message, contains('403'));
      for (final private in [
        'fixture.invalid',
        'private-fixture',
        'SourinCoreException',
      ]) {
        expect(snackbar.data.visuals.message, isNot(contains(private)));
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Miuix action invokes its original callback once without stealing focus',
    (tester) async {
      final context = await host(tester);
      final before = FocusManager.instance.primaryFocus;
      var calls = 0;
      showAppToast(
        context,
        '请求失败',
        style: AppToastStyle(
          icon: AppIcons.error_outline,
          actionLabel: '重试',
          onAction: () => calls++,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      expect(FocusManager.instance.primaryFocus, same(before));
      await tester.tap(find.text('重试'));
      await tester.pump();
      expect(calls, 1);
      expect(tester.takeException(), isNull);
    },
  );
}

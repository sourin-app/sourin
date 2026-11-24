import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/data_manage_page.dart';
import 'package:sourin_spike/ui/widgets/app_dialog_shell.dart';
import 'package:sourin_spike/ui/widgets/settings_kit.dart';

class CacheBackend {
  bool failStats = false;
  bool enabled = true;
  int limit = PlaybackDiskCache.defaultLimitBytes;
  final calls = <(String, Map<String, dynamic>)>[];
  final entries = <Map<String, dynamic>>[
    {
      'content_key': 'a' * 64,
      'title': 'Fixture A',
      'episode_title': 'Episode 1',
      'bytes': 768,
      'blocks': 1,
      'ranges': [
        {
          'kind': 'segment',
          'start_bytes': 0,
          'end_bytes_exclusive': 768,
          'start_ms': 0,
          'end_ms': 5000,
        },
      ],
    },
    {
      'content_key': 'b' * 64,
      'title': 'Fixture B',
      'episode_title': 'Episode 2',
      'bytes': 256,
      'blocks': 1,
      'ranges': [
        {
          'kind': 'range',
          'start_bytes': 100,
          'end_bytes_exclusive': 356,
          'start_ms': null,
          'end_ms': null,
        },
      ],
    },
  ];
  Map<String, dynamic> stats() => {
    'enabled': enabled,
    'limit_bytes': limit,
    'used_bytes': entries.fold<int>(
      0,
      (sum, entry) => sum + (entry['bytes'] as int),
    ),
    'metadata_bytes': 4096,
    'reserved_bytes': 0,
    'pinned_blocks': 1,
    'prefetch_paused': false,
    'last_error': null,
    'entries': entries,
  };
  Future<dynamic> call(String command, Map<String, dynamic> args) async {
    calls.add((command, Map<String, dynamic>.from(args)));
    if (command == 'playback_cache_stats') {
      if (failStats)
        throw StateError(
          'private response https://private.invalid/media?token=fixture-only',
        );
      return stats();
    }
    if (command == 'playback_cache_configure') {
      if (args['enabled'] case final bool value) enabled = value;
      if (args.containsKey('limit_bytes')) {
        // The fixture acknowledgement intentionally differs from the input.
        // The UI must render acknowledged state, not an optimistic slider value.
        limit = 2 * 1024 * 1024 * 1024;
      }
      return stats();
    }
    if (command == 'playback_cache_clear') {
      if (args['content_key'] == 'a' * 64) {
        entries.removeWhere((entry) => entry['content_key'] == 'a' * 64);
        return {
          'deleted_blocks': 1,
          'freed_bytes': 768,
          'skipped_pinned_blocks': 0,
        };
      }
      return {
        'deleted_blocks': 0,
        'freed_bytes': 0,
        'skipped_pinned_blocks': 1,
      };
    }
    throw StateError('unexpected isolated cache command');
  }
}

Widget host(Brightness brightness) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: const AppScaffold(
      child: SingleChildScrollView(child: PlaybackDiskCacheSection()),
    ),
  );
}

Future<void> press(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  late CacheBackend backend;
  setUp(() {
    UiPrefs.debugResetForTest();
    backend = CacheBackend();
    PlaybackDiskCache.debugTransport = backend.call;
  });
  tearDown(() {
    PlaybackDiskCache.debugTransport = null;
    UiPrefs.debugResetForTest();
  });

  for (final brightness in Brightness.values) {
    testWidgets(
      'cache management renders actual Miuix controls and separate units at ${brightness.name}',
      (tester) async {
        tester.view.physicalSize = const Size(420, 1200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(host(brightness));
        await tester.pumpAndSettle();
        expect(find.byType(miuix.MiuixSwitch), findsOneWidget);
        expect(find.text('视频播放缓存'), findsOneWidget);
        expect(find.text('Fixture A · Episode 1'), findsOneWidget);
        expect(find.text('Fixture B · Episode 2'), findsOneWidget);
        expect(find.text('0:00–0:05'), findsOneWidget);
        expect(find.text('字节 100–355'), findsOneWidget);
        expect(find.text('已用 / 上限'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'cancel performs no clear and confirm targets only the selected item',
    (tester) async {
      await tester.pumpWidget(host(Brightness.light));
      await tester.pumpAndSettle();
      final item = find.byKey(ValueKey('playback-cache-clear-${'a' * 64}'));
      await press(tester, item);
      expect(find.byType(AppDialogShell), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(
        backend.calls.where((call) => call.$1 == 'playback_cache_clear'),
        isEmpty,
      );
      await press(tester, item);
      await tester.tap(find.text('确认清理'));
      await tester.pumpAndSettle();
      final clears = backend.calls
          .where((call) => call.$1 == 'playback_cache_clear')
          .toList();
      expect(clears.single.$2, {'content_key': 'a' * 64});
      expect(find.text('Fixture A · Episode 1'), findsNothing);
      expect(find.text('Fixture B · Episode 2'), findsOneWidget);
      await press(
        tester,
        find.byKey(const ValueKey('playback-cache-clear-all')),
      );
      await tester.tap(find.text('确认清理'));
      await tester.pumpAndSettle();
      expect(
        backend.calls
            .where((call) => call.$1 == 'playback_cache_clear')
            .last
            .$2,
        isEmpty,
      );
      expect(find.textContaining('保留 1 个使用中的媒体块'), findsOneWidget);
      expect(find.text('Fixture B · Episode 2'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'capacity renders the native acknowledgement instead of the submitted choice',
    (tester) async {
      await tester.pumpWidget(host(Brightness.light));
      await tester.pumpAndSettle();
      await press(tester, find.text('1 GiB'));
      expect(
        backend.calls
            .where((call) => call.$1 == 'playback_cache_configure')
            .single
            .$2,
        {'limit_bytes': 1024 * 1024 * 1024},
      );
      final choice = tester.widget<SettingsGestureChoice<int>>(
        find.byType(SettingsGestureChoice<int>),
      );
      expect(choice.value, 2 * 1024 * 1024 * 1024);
      final row = find.byWidgetPredicate(
        (widget) => widget is SettingsInfoRow && widget.label == '已用 / 上限',
      );
      expect(
        find.descendant(
          of: row,
          matching: find.textContaining(
            ClipDownloader.humanBytes(backend.limit),
          ),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unavailable stats remain an explicit error and retry obtains real state',
    (tester) async {
      backend.failStats = true;
      await tester.pumpWidget(host(Brightness.dark));
      await tester.pumpAndSettle();
      expect(find.text('视频播放缓存暂不可用，请稍后重试'), findsOneWidget);
      expect(find.textContaining('private.invalid'), findsNothing);
      expect(find.text('尚无已完成的播放缓存'), findsNothing);
      backend.failStats = false;
      await press(tester, find.byKey(const ValueKey('playback-cache-refresh')));
      expect(find.text('视频播放缓存暂不可用，请稍后重试'), findsNothing);
      expect(find.text('Fixture A · Episode 1'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

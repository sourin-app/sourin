import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/data_manage_page.dart';
import 'package:sourin_spike/ui/settings/playback_cache_manage_page.dart';
import 'package:sourin_spike/ui/widgets/app_dialog_shell.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/settings_kit.dart';

final _largeEp1Key = 'a' * 64;
final _largeEp2Key = 'b' * 64;
final _midEp1Key = 'c' * 64;
final _smallEp1Key = 'd' * 64;

class CacheBackend {
  bool failStats = false;
  bool enabled = true;
  int limit = PlaybackDiskCache.defaultLimitBytes;
  final Set<String> pinnedKeys = <String>{};
  final calls = <(String, Map<String, dynamic>)>[];
  final entries = <Map<String, dynamic>>[
    {
      'content_key': _smallEp1Key,
      'title': 'Film Small',
      'episode_title': 'Small Ep 1',
      'bytes': 256,
      'blocks': 1,
      'ranges': [
        {
          'kind': 'range',
          'start_bytes': 0,
          'end_bytes_exclusive': 256,
          'start_ms': null,
          'end_ms': null,
        },
      ],
    },
    {
      'content_key': _largeEp1Key,
      'title': 'Film Large',
      'episode_title': 'Large Ep 1',
      'bytes': 512,
      'blocks': 1,
      'ranges': [
        {
          'kind': 'segment',
          'start_bytes': 0,
          'end_bytes_exclusive': 512,
          'start_ms': 0,
          'end_ms': 5000,
        },
      ],
    },
    {
      'content_key': _largeEp2Key,
      'title': 'Film Large',
      'episode_title': 'Large Ep 2',
      'bytes': 768,
      'blocks': 1,
      'ranges': [
        {
          'kind': 'segment',
          'start_bytes': 0,
          'end_bytes_exclusive': 768,
          'start_ms': 5000,
          'end_ms': 10000,
        },
      ],
    },
    {
      'content_key': _midEp1Key,
      'title': 'Film Mid',
      'episode_title': 'Mid Ep 1',
      'bytes': 600,
      'blocks': 1,
      'ranges': [
        {
          'kind': 'segment',
          'start_bytes': 0,
          'end_bytes_exclusive': 600,
          'start_ms': 0,
          'end_ms': 4000,
        },
      ],
    },
  ];

  int get usedBytes =>
      entries.fold<int>(0, (sum, entry) => sum + (entry['bytes'] as int));

  int get diskBytes => usedBytes + 4096;

  Map<String, dynamic> stats() => {
    'enabled': enabled,
    'limit_bytes': limit,
    'used_bytes': usedBytes,
    'metadata_bytes': 4096,
    'reserved_bytes': 0,
    'pinned_blocks': pinnedKeys.length,
    'prefetch_paused': false,
    'last_error': null,
    'entries': List<Map<String, dynamic>>.from(entries),
  };

  Future<dynamic> call(String command, Map<String, dynamic> args) async {
    calls.add((command, Map<String, dynamic>.from(args)));
    if (command == 'playback_cache_stats') {
      if (failStats) {
        throw StateError(
          'private response https://private.invalid/media?token=fixture-only',
        );
      }
      return stats();
    }
    if (command == 'playback_cache_configure') {
      if (args['enabled'] case final bool value) enabled = value;
      if (args.containsKey('limit_bytes')) {
        // Return a distinct acknowledged limit to verify UI renders native state.
        limit = 2 * 1024 * 1024 * 1024;
      }
      return stats();
    }
    if (command == 'playback_cache_clear') {
      final key = args['content_key'] as String?;
      if (key != null) {
        if (pinnedKeys.contains(key)) {
          return {
            'deleted_blocks': 0,
            'freed_bytes': 0,
            'skipped_pinned_blocks': 1,
          };
        }
        var freed = 0;
        var deleted = 0;
        entries.removeWhere((entry) {
          if (entry['content_key'] != key) return false;
          freed += entry['bytes'] as int;
          deleted += entry['blocks'] as int;
          return true;
        });
        return {
          'deleted_blocks': deleted,
          'freed_bytes': freed,
          'skipped_pinned_blocks': 0,
        };
      }
      var freed = 0;
      var deleted = 0;
      var skipped = 0;
      entries.removeWhere((entry) {
        if (pinnedKeys.contains(entry['content_key'])) {
          skipped += entry['blocks'] as int;
          return false;
        }
        freed += entry['bytes'] as int;
        deleted += entry['blocks'] as int;
        return true;
      });
      return {
        'deleted_blocks': deleted,
        'freed_bytes': freed,
        'skipped_pinned_blocks': skipped,
      };
    }
    throw StateError('unexpected isolated cache command: $command');
  }
}

Widget host(Brightness brightness) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => ToastHost(
      child: AppThemeHost(data: theme, child: child!),
    ),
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
      'summary card renders Miuix controls and compact overview without flattening items at ${brightness.name}',
      (tester) async {
        tester.view.physicalSize = const Size(420, 1200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(host(brightness));
        await tester.pumpAndSettle();

        expect(find.byType(miuix.MiuixSwitch), findsOneWidget);
        expect(find.text('视频播放缓存'), findsOneWidget);
        expect(find.text('跨重启保留播放缓存'), findsOneWidget);
        expect(find.text('容量上限'), findsOneWidget);
        expect(find.text('1 GB'), findsOneWidget);
        expect(
          find.text(
            '已用 ${ClipDownloader.humanBytes(backend.diskBytes)} / 上限 ${ClipDownloader.humanBytes(backend.limit)}',
          ),
          findsOneWidget,
        );
        expect(find.text('已缓存 3 部影片（4 集）'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('playback-cache-usage-bar')),
          findsOneWidget,
        );
        expect(find.text('管理缓存明细'), findsOneWidget);
        expect(find.text('清理全部缓存'), findsOneWidget);

        expect(find.text('Film Large'), findsNothing);
        expect(find.text('Film Mid'), findsNothing);
        expect(find.text('Film Small'), findsNothing);
        expect(find.text('Large Ep 1'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'manage page groups movies descending by size and supports search, episode clear, movie clear and batch clear',
    (tester) async {
      tester.view.physicalSize = const Size(960, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(host(Brightness.light));
      await tester.pumpAndSettle();

      await press(tester, find.byKey(const ValueKey('playback-cache-manage')));
      expect(find.byType(PlaybackCacheManagePage), findsOneWidget);
      expect(find.text('视频缓存明细'), findsOneWidget);
      expect(
        find.text(
          '共 3 部影片（4 集） · ${ClipDownloader.humanBytes(backend.usedBytes)}',
        ),
        findsOneWidget,
      );

      final largeTop = tester.getTopLeft(find.text('Film Large')).dy;
      final midTop = tester.getTopLeft(find.text('Film Mid')).dy;
      final smallTop = tester.getTopLeft(find.text('Film Small')).dy;
      expect(largeTop, lessThan(midTop));
      expect(midTop, lessThan(smallTop));

      final searchField = find.byKey(const ValueKey('playback-cache-search'));
      await tester.enterText(searchField, 'Mid');
      await tester.pumpAndSettle();
      expect(find.text('匹配 1 / 3 部影片'), findsOneWidget);
      expect(find.text('Film Mid'), findsOneWidget);
      expect(find.text('Film Large'), findsNothing);
      expect(find.text('Film Small'), findsNothing);

      await tester.enterText(searchField, 'Unmatched');
      await tester.pumpAndSettle();
      expect(find.text('没有找到匹配的影片缓存'), findsOneWidget);
      await press(tester, find.text('清空搜索'));
      expect(find.text('Film Large'), findsOneWidget);
      expect(find.text('Film Mid'), findsOneWidget);
      expect(find.text('Film Small'), findsOneWidget);

      // Expand Film Large and verify descending episode order plus cancel/confirm single clear.
      await press(tester, find.text('Film Large'));
      expect(find.text('Large Ep 2'), findsOneWidget);
      expect(find.text('Large Ep 1'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Large Ep 2')).dy,
        lessThan(tester.getTopLeft(find.text('Large Ep 1')).dy),
      );

      final ep2Clear = find.byKey(
        ValueKey('playback-cache-clear-$_largeEp2Key'),
      );
      await press(tester, ep2Clear);
      expect(find.byType(AppDialogShell), findsOneWidget);
      expect(find.text('清理分集缓存'), findsOneWidget);
      await press(tester, find.text('取消'));
      expect(
        backend.calls.where((c) => c.$1 == 'playback_cache_clear'),
        isEmpty,
      );

      await press(tester, ep2Clear);
      await press(tester, find.text('确认清理'));
      final firstClear = backend.calls
          .where((c) => c.$1 == 'playback_cache_clear')
          .toList();
      expect(firstClear, hasLength(1));
      expect(firstClear.single.$2, {'content_key': _largeEp2Key});
      expect(find.text('Large Ep 2'), findsNothing);
      expect(find.text('Large Ep 1'), findsOneWidget);
      expect(find.text('1 集 · 512 B'), findsOneWidget);

      // Clear an entire movie group.
      await press(
        tester,
        find.byKey(const ValueKey('playback-cache-group-clear-Film Mid')),
      );
      expect(find.text('清理影片缓存'), findsOneWidget);
      await press(tester, find.text('确认清理'));
      expect(
        backend.calls.where((c) => c.$1 == 'playback_cache_clear').last.$2,
        {'content_key': _midEp1Key},
      );
      expect(find.text('Film Mid'), findsNothing);

      // Batch multi-select clear with one pinned movie preserved.
      backend.pinnedKeys.add(_smallEp1Key);
      await press(
        tester,
        find.byKey(const ValueKey('playback-cache-enter-multiselect')),
      );
      expect(find.text('全选'), findsOneWidget);
      expect(find.text('删除选中（0）'), findsOneWidget);
      await press(
        tester,
        find.byKey(const ValueKey('playback-cache-select-all')),
      );
      expect(find.text('取消全选'), findsOneWidget);
      expect(find.text('删除选中（2）'), findsOneWidget);

      await press(
        tester,
        find.byKey(const ValueKey('playback-cache-delete-selected')),
      );
      expect(find.text('批量清理视频缓存'), findsOneWidget);
      await press(tester, find.text('确认清理'));

      final batchKeys = backend.calls
          .where((c) => c.$1 == 'playback_cache_clear')
          .skip(2)
          .map((c) => c.$2['content_key'])
          .toSet();
      expect(batchKeys, {_largeEp1Key, _smallEp1Key});
      expect(find.text('Film Large'), findsNothing);
      expect(find.text('Film Small'), findsOneWidget);
      expect(find.textContaining('部分正在播放的缓存已保留'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('playback-cache-enter-multiselect')),
        findsOneWidget,
      );

      // Pop back via header back button and verify refreshed overview.
      await press(tester, find.byKey(const ValueKey('page-header-back')));
      expect(find.byType(PlaybackCacheManagePage), findsNothing);
      expect(find.text('已缓存 1 部影片（1 集）'), findsOneWidget);

      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'clear all cancel performs no clear and confirm preserves pinned blocks',
    (tester) async {
      backend.pinnedKeys.add(_smallEp1Key);
      await tester.pumpWidget(host(Brightness.light));
      await tester.pumpAndSettle();

      final clearAll = find.byKey(const ValueKey('playback-cache-clear-all'));
      await press(tester, clearAll);
      expect(find.byType(AppDialogShell), findsOneWidget);
      expect(find.text('清理全部缓存'), findsWidgets);
      expect(find.textContaining('将清理 3 部影片（4 集）的本地缓存'), findsOneWidget);
      await press(tester, find.text('取消'));
      expect(
        backend.calls.where((call) => call.$1 == 'playback_cache_clear'),
        isEmpty,
      );

      await press(tester, clearAll);
      await press(tester, find.text('确认清理'));
      final clears = backend.calls
          .where((call) => call.$1 == 'playback_cache_clear')
          .toList();
      expect(clears, hasLength(1));
      expect(clears.single.$2, isEmpty);
      expect(find.textContaining('部分正在播放的缓存已保留'), findsOneWidget);
      expect(find.text('已缓存 1 部影片（1 集）'), findsOneWidget);

      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'capacity and retention toggle render the native acknowledgement instead of optimistic choice',
    (tester) async {
      await tester.pumpWidget(host(Brightness.light));
      await tester.pumpAndSettle();

      await press(tester, find.text('1 GB'));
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
      expect(
        find.text(
          '已用 ${ClipDownloader.humanBytes(backend.diskBytes)} / 上限 ${ClipDownloader.humanBytes(backend.limit)}',
        ),
        findsOneWidget,
      );

      await press(tester, find.byKey(const ValueKey('playback-cache-enabled')));
      expect(
        backend.calls
            .where((call) => call.$1 == 'playback_cache_configure')
            .last
            .$2,
        {'enabled': false},
      );
      expect(
        tester.widget<miuix.MiuixSwitch>(find.byType(miuix.MiuixSwitch)).value,
        isFalse,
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
      expect(find.text('暂无已缓存影片'), findsNothing);
      expect(
        find.byKey(const ValueKey('playback-cache-manage')),
        findsNothing,
      );

      backend.failStats = false;
      await press(tester, find.byKey(const ValueKey('playback-cache-refresh')));
      expect(find.text('视频播放缓存暂不可用，请稍后重试'), findsNothing);
      expect(find.text('已缓存 3 部影片（4 集）'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('playback-cache-manage')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );
}

import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/download_dir.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/playback_page.dart';
import 'package:sourin_spike/ui/widgets/player_settings_sheet.dart';

class _CancelSaveSelector extends FileSelectorPlatform {
  int getSaveLocationCalls = 0;

  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) async {
    getSaveLocationCalls++;
    return null;
  }
}

Widget _testHost(Widget child) {
  final theme = AppTheme.themeFor(Brightness.dark);
  return MaterialApp(
    theme: theme,
    builder: (context, c) => AppThemeHost(data: theme, child: c ?? const SizedBox()),
    home: Scaffold(body: child),
  );
}

PlayerSettingsSheet _buildSheet() {
  return PlayerSettingsSheet(
    isLive: false,
    subtitleTracks: const <PlayerTrackOption>[
      PlayerTrackOption(id: 'no', label: '关闭'),
    ],
    audioTracks: const <PlayerTrackOption>[
      PlayerTrackOption(id: 'auto', label: '默认'),
    ],
    currentSubtitleId: 'no',
    currentAudioId: 'auto',
    externalSubtitleName: null,
    mpvStyle: const <String, String>{},
    endAction: PlayEndAction.autoNext,
    countdownBeforeNext: true,
    autoSkip: false,
    rate: 1.0,
    onSetRate: (_) {},
    isPlaying: false,
    clipDownloading: false,
    clipDownloaded: false,
    clipDownloadError: null,
    onSetConcurrency: (_) {},
    onDownloadClip: () {},
    onOpenClipDir: () {},
    onPickSubtitle: (_) {},
    onPickAudio: (_) {},
    onLoadSubtitleFile: (_) {},
    onRemoveExternalSubtitle: () {},
    onSetMpvProperty: (_, _) {},
    onSetEndAction: (_) {},
    onSetCountdown: (_) {},
    onSetAutoSkip: (_) {},
    onClose: () {},
  );
}

void main() {
  const signedUrl =
      'https://fixture-user:fixture-password@media.example.invalid/'
      'private-file-id/master.m3u8?verify=fixture-signature&expires=1790000000';

  test(
    'playback URL does not expose credentials, private path or signed query',
    () {
      final text = AppLog.redact('Failed to open $signedUrl; HTTP status=403');
      for (final value in [
        'fixture-user',
        'fixture-password',
        'private-file-id',
        'fixture-signature',
        '1790000000',
      ]) {
        expect(text, isNot(contains(value)));
      }
      expect(text, contains('HTTP status=403'));
    },
  );

  for (final header in [
    'Cookie',
    'Set-Cookie',
    'Authorization',
    'Video-Auth',
  ]) {
    test(
      '$header hides the entire value including spaces and later cookies',
      () {
        final text = AppLog.redact(
          'headers={$header: first=fixture-first; '
          '__puus=fixture-new-token; extra=fixture-last value}',
        );
        for (final value in [
          'fixture-first',
          'fixture-new-token',
          'fixture-last',
        ]) {
          expect(text, isNot(contains(value)));
        }
      },
    );
  }

  test(
    'list-shaped headers and line breaks cannot leak response credentials',
    () {
      final text = AppLog.redact(
        'headers=[["Cookie", "a=fixture-first; __puus=fixture-last"]]\n'
        'headers=[["Video-Auth", "fixture-video-auth"]]\n'
        'HTTP status=403',
      );
      expect(text, isNot(contains('fixture-')));
      expect(text, contains('HTTP status=403'));
      expect(AppLog.redact(text), text);
    },
  );

  test(
    'sanitized playback entry is identical in console, memory and disk',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'sourin-safe-log-',
      );
      final originalPrint = debugPrint;
      final originalOverride = AppLog.debugLogDirOverride;
      final console = <String>[];
      try {
        AppLog.debugClear();
        AppLog.debugSetEnabled(true);
        AppLog.debugLogDirOverride = directory.path;
        debugPrint = (String? message, {int? wrapWidth}) =>
            console.add(message ?? '');
        AppLog.write('PLAY', '起播 url=$signedUrl');
        AppLog.write(
          'PLAY',
          'headers={Cookie: a=fixture-first; __puus=fixture-last}',
        );
        for (var attempt = 0; attempt < 20; attempt++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await AppLog.debugFlushNow();
          if ((await AppLog.todayFile()).existsSync()) break;
        }
        final disk = await (await AppLog.todayFile()).readAsString();
        final memory = AppLog.lines.map((line) => line.text).join('\n');
        for (final output in [console.join('\n'), memory, disk]) {
          expect(output, contains('起播'));
          for (final value in [
            'fixture-first',
            'fixture-last',
            'fixture-user',
            'fixture-password',
            'private-file-id',
            'fixture-signature',
          ]) {
            expect(output, isNot(contains(value)));
          }
        }
        expect(disk.replaceAll('\r\n', '\n').trim(), memory.trim());
      } finally {
        debugPrint = originalPrint;
        AppLog.debugClear();
        AppLog.debugLogDirOverride = originalOverride;
        await directory.delete(recursive: true);
      }
    },
  );

  group('currentLogFilePath & exportTextWithDiskLogs', () {
    test('currentLogFilePath returns absolute today file path and respects ensureDir', () async {
      final base = await Directory.systemTemp.createTemp('sourin-log-path-');
      final originalOverride = AppLog.debugLogDirOverride;
      try {
        final targetDir = '${base.path}${Platform.pathSeparator}nested_logs';
        AppLog.debugClear();
        AppLog.debugLogDirOverride = targetDir;

        final previewPath = await AppLog.currentLogFilePath(ensureDir: false);
        expect(File(previewPath).isAbsolute, isTrue);
        expect(previewPath, endsWith('.log'));
        expect(previewPath, contains('sourin-'));
        expect(Directory(targetDir).existsSync(), isFalse);

        final ensuredPath = await AppLog.currentLogFilePath();
        expect(ensuredPath, previewPath);
        expect(Directory(targetDir).existsSync(), isTrue);
      } finally {
        AppLog.debugClear();
        AppLog.debugLogDirOverride = originalOverride;
        await base.delete(recursive: true);
      }
    });

    test('exportTextWithDiskLogs flushes Dart logs, merges Rust disk logs and redacts secrets', () async {
      final directory = await Directory.systemTemp.createTemp('sourin-merge-log-');
      final originalOverride = AppLog.debugLogDirOverride;
      try {
        AppLog.debugClear();
        AppLog.debugSetEnabled(true);
        AppLog.debugLogDirOverride = directory.path;

        final logPath = await AppLog.currentLogFilePath();
        await File(logPath).writeAsString(
          '2026-12-15 10:00:01.000 [streamproxy] upstream failed url=https://rust-user:rust-pass@cdn.example.invalid/secret/seg.ts?token=rustSecretTok Authorization: Bearer rustBearerSecret123456\n'
          '2026-12-15 10:00:02.000 [PAN] headers={Cookie: __puus=panSecretCookie; uid=42} status=403\n'
          '2026-12-15 10:00:03.000 [PLAY] resolve_stream ok source=demo\n',
          flush: true,
        );

        AppLog.write('PLAY', 'Dart 起播记录 status=200');
        final exported = await AppLog.exportTextWithDiskLogs(
          header: 'ENV-HEADER\n版本：sourin-core 0.1.0',
        );

        expect(exported, contains('ENV-HEADER'));
        expect(exported, contains('[streamproxy]'));
        expect(exported, contains('[PAN]'));
        expect(exported, contains('resolve_stream ok source=demo'));
        expect(exported, contains('Dart 起播记录 status=200'));
        expect(exported, contains('host=cdn.example.invalid'));
        for (final leaked in [
          'rust-user',
          'rust-pass',
          '/secret/seg.ts',
          'rustSecretTok',
          'rustBearerSecret123456',
          'panSecretCookie',
        ]) {
          expect(exported, isNot(contains(leaked)));
        }
      } finally {
        AppLog.debugClear();
        AppLog.debugLogDirOverride = originalOverride;
        await directory.delete(recursive: true);
      }
    });

    test('exportTextWithDiskLogs truncates tail by bytes/lines cleanly and falls back to memory when disk absent', () async {
      final directory = await Directory.systemTemp.createTemp('sourin-tail-log-');
      final originalOverride = AppLog.debugLogDirOverride;
      try {
        AppLog.debugClear();
        AppLog.debugSetEnabled(false);
        AppLog.debugLogDirOverride = directory.path;

        AppLog.write('PLAY', '仅内存行 token=memSecretToken123');
        final fallback = await AppLog.exportTextWithDiskLogs();
        expect(fallback, contains('仅内存行'));
        expect(fallback, isNot(contains('memSecretToken123')));
        expect(fallback, contains('已回退内存缓冲'));

        final logPath = await AppLog.currentLogFilePath();
        final buf = StringBuffer();
        for (var i = 0; i < 40; i++) {
          buf.writeln('2026-12-15 10:00:${i.toString().padLeft(2, '0')}.000 [PLAY] 中文日志行 #$i');
        }
        await File(logPath).writeAsString(buf.toString(), flush: true);

        final tailText = await AppLog.exportTextWithDiskLogs(
          maxTailLines: 5,
          maxTailBytes: 512,
        );
        expect(tailText, contains('中文日志行 #39'));
        expect(tailText, isNot(contains('中文日志行 #0\n')));
      } finally {
        AppLog.debugSetEnabled(true);
        AppLog.debugClear();
        AppLog.debugLogDirOverride = originalOverride;
        await directory.delete(recursive: true);
      }
    });
  });

  group('buildPlaybackDiagnosticReport', () {
    const sampleJwt =
        'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.'
        'eyJzdWIiOiJ1c2VyMTIzNDU2Nzg5In0.'
        'SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c';

    test('includes all structured sections and strictly redacts URL/Header/Token/Cookie/Authorization/JWT', () {
      final stack = List<String>.generate(
        30,
        (i) => '#$i   Player._open (https://u$i:p$i@stack.example.invalid/p/$i?token=stkTok$i)',
      ).join('\n');
      final logs = <String>[
        for (var i = 0; i < 70; i++)
          '2026-12-15 12:00:${(i % 60).toString().padLeft(2, '0')}.000 [PLAY] line-$i',
        '2026-12-15 12:01:01.000 [streamproxy] GET https://log-u:log-p@proxy.example.invalid/private/a.m3u8?sig=logSig123 HTTP 403',
        '2026-12-15 12:01:02.000 [PAN] X-Auth-Token: headerSecretXYZ Cookie: sid=cookieSecretABC; __puus=puusSecretDEF',
      ];

      final report = AppLog.buildPlaybackDiagnosticReport(
        timestamp: DateTime.utc(2026, 12, 15, 13, 54, 47),
        appVersion: 'sourin-core 0.1.0',
        platform: 'macos · 15.2',
        deviceKind: '桌面（鼠标键盘）',
        mediaTitle: '测试影片',
        mediaId: 'https://id-user:id-pass@media.example.invalid/vod/999?access_token=idSecretTok',
        episode: '第 01 集',
        episodeIndex: 0,
        sourceName: '测试聚合源',
        sourceId: 'src-01',
        currentLine: '蓝光主线',
        candidates: const <PlaybackDiagnosticCandidate>[
          PlaybackDiagnosticCandidate(
            line: '蓝光主线',
            label: '子源A · 蓝光',
            quality: '1080p',
            latencyMs: 120,
            durationSec: 1450,
            valid: true,
            isCurrent: true,
            note: 'referer=https://ref-u:ref-p@ref.example.invalid/s/abc?pwd=refPwd',
          ),
          PlaybackDiagnosticCandidate(
            line: '备用线路',
            label: '子源B · 样片',
            quality: '720p',
            latencyMs: 380,
            durationSec: 20,
            isShortClip: true,
            valid: false,
            note: 'Authorization: Bearer candBearerSecret999',
          ),
        ],
        failureStage: 'open_stream',
        errorKind: 'network_403',
        rawError:
            'HTTP status=403 url=https://err-u:err-p@edge.example.invalid/live/key.m3u8?sign=errSign999 '
            '{"access_token": "jsonTokSecret777", "refresh_token": "jsonRefSecret888"} '
            'jwt=$sampleJwt',
        proxyDiagnostic:
            'origin=https://diag-u:diag-p@origin.example.invalid/path/file.mp4?token=diagTok '
            'stage=upstream_fetch status=403 Set-Cookie: session=diagSetCookie123; HttpOnly',
        stackTrace: stack,
        maxStackLines: 10,
        recentLogs: logs,
        maxRecentLogLines: 60,
      );

      // 结构字段齐全
      expect(report, contains('=== Sourin 播放诊断报告 ==='));
      expect(report, contains('2026-12-15T13:54:47.000Z'));
      expect(report, contains('sourin-core 0.1.0'));
      expect(report, contains('macos · 15.2'));
      expect(report, contains('测试影片'));
      expect(report, contains('第 01 集'));
      expect(report, contains('测试聚合源'));
      expect(report, contains('src-01'));
      expect(report, contains('蓝光主线'));
      expect(report, contains('[当前]'));
      expect(report, contains('清晰度=1080p'));
      expect(report, contains('延迟=120ms'));
      expect(report, contains('时长=1450s'));
      expect(report, contains('状态=有效'));
      expect(report, contains('时长=20s(短片)'));
      expect(report, contains('状态=无效'));
      expect(report, contains('失败阶段：open_stream'));
      expect(report, contains('错误分类：network_403'));
      expect(report, contains('HTTP status=403'));
      expect(report, contains('host=edge.example.invalid'));
      expect(report, contains('host=origin.example.invalid'));
      expect(report, contains('其余 20 行已截断'));
      expect(report, contains('共 60 行'));
      expect(report, contains('[streamproxy]'));
      expect(report, contains('[PAN]'));
      expect(report, isNot(contains('line-0\n')));

      // 所有敏感信息必须严格脱敏
      for (final secret in [
        'id-user',
        'id-pass',
        'idSecretTok',
        'ref-u',
        'ref-p',
        'refPwd',
        'candBearerSecret999',
        'err-u',
        'err-p',
        'errSign999',
        'jsonTokSecret777',
        'jsonRefSecret888',
        sampleJwt,
        'SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c',
        'diag-u',
        'diag-p',
        'diagTok',
        'diagSetCookie123',
        'stkTok0',
        'log-u',
        'log-p',
        'logSig123',
        'headerSecretXYZ',
        'cookieSecretABC',
        'puusSecretDEF',
      ]) {
        expect(report, isNot(contains(secret)), reason: '报告泄露了敏感内容：$secret');
      }

      // 再次脱敏应幂等
      expect(AppLog.redact(report), report);
    });

    test('buildPlaybackDiagnosticReportWithDiskLogs includes flushed Dart and Rust disk logs', () async {
      final directory = await Directory.systemTemp.createTemp('sourin-diag-disk-');
      final originalOverride = AppLog.debugLogDirOverride;
      try {
        AppLog.debugClear();
        AppLog.debugSetEnabled(true);
        AppLog.debugLogDirOverride = directory.path;

        final logPath = await AppLog.currentLogFilePath();
        await File(logPath).writeAsString(
          '2026-12-15 12:30:00.000 [streamproxy] upstream timeout host=cdn.example.invalid token=diskRustSecret\n',
          flush: true,
        );
        AppLog.write('PLAY', 'Dart 起播失败 Cookie: sid=diskDartSecret');

        final report = await AppLog.buildPlaybackDiagnosticReportWithDiskLogs(
          mediaTitle: '测试剧集',
          failureStage: 'resolve',
          rawError: 'timeout',
        );

        expect(report, contains('[streamproxy]'));
        expect(report, contains('Dart 起播失败'));
        expect(report, isNot(contains('diskRustSecret')));
        expect(report, isNot(contains('diskDartSecret')));
      } finally {
        AppLog.debugClear();
        AppLog.debugLogDirOverride = originalOverride;
        await directory.delete(recursive: true);
      }
    });
  });

  group('DownloadDir.revealFile', () {
    test('resolves platform-specific reveal commands accurately', () {
      final mac = DownloadDir.revealFileCommand(
        filePath: '/tmp/logs/sourin-2026-12-15.log',
        parentDir: '/tmp/logs',
        operatingSystem: 'macos',
      );
      expect(mac?.executable, 'open');
      expect(mac?.arguments, <String>['-R', '/tmp/logs/sourin-2026-12-15.log']);

      final win = DownloadDir.revealFileCommand(
        filePath: 'C:/Users/demo/logs/sourin-2026-12-15.log',
        parentDir: 'C:/Users/demo/logs',
        operatingSystem: 'windows',
      );
      expect(win?.executable, 'explorer');
      expect(
        win?.arguments,
        <String>[r'/select,C:\Users\demo\logs\sourin-2026-12-15.log'],
      );

      final linux = DownloadDir.revealFileCommand(
        filePath: '/home/demo/logs/sourin-2026-12-15.log',
        parentDir: '/home/demo/logs',
        operatingSystem: 'linux',
      );
      expect(linux?.executable, 'xdg-open');
      expect(linux?.arguments, <String>['/home/demo/logs']);

      final android = DownloadDir.revealFileCommand(
        filePath: '/data/logs/sourin-2026-12-15.log',
        parentDir: '/data/logs',
        operatingSystem: 'android',
      );
      expect(android, isNull);
    });

    test('returns false for empty or missing file and parent directory', () async {
      expect(await DownloadDir.revealFile(''), isFalse);
      final missing =
          '${Directory.systemTemp.path}${Platform.pathSeparator}sourin-nonexistent-dir-999999${Platform.pathSeparator}none.log';
      expect(await DownloadDir.revealFile(missing), isFalse);
    });
  });

  group('Log entry points UI & behavior', () {
    testWidgets('PlaybackSettingsPage renders reveal log location button', (t) async {
      final tmp = Directory.systemTemp.createTempSync('sourin-playback-log-ui-');
      UiPrefs.debugResetForTest();
      DownloadDir.debugReset();
      ClipDownloader.debugSetDataDir(tmp.path);
      PlaybackDiskCache.debugTransport = (command, args) async {
        if (command == 'playback_cache_stats') {
          return {
            'enabled': true,
            'limit_bytes': PlaybackDiskCache.defaultLimitBytes,
            'used_bytes': 0,
            'metadata_bytes': 0,
            'reserved_bytes': 0,
            'pinned_blocks': 0,
            'prefetch_paused': false,
            'last_error': null,
            'entries': const <Map<String, dynamic>>[],
          };
        }
        throw StateError('Unexpected cache command: $command');
      };
      addTearDown(() {
        PlaybackDiskCache.debugTransport = null;
        ClipDownloader.debugSetDataDir(null);
        DownloadDir.debugReset();
        UiPrefs.debugResetForTest();
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      await t.binding.setSurfaceSize(const Size(1280, 1800));
      addTearDown(() => t.binding.setSurfaceSize(null));

      await t.pumpWidget(_testHost(const PlaybackSettingsPage()));
      for (var i = 0; i < 6; i++) {
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await t.pump(const Duration(milliseconds: 20));
      }

      expect(find.text('导出为日志文件'), findsOneWidget);
      expect(find.text('打开日志所在位置'), findsOneWidget);
      expect(find.text('复制到剪贴板'), findsOneWidget);
      expect(find.text('复制环境信息'), findsOneWidget);
    });

    testWidgets('PlayerSettingsSheet canceling save dialog does not write into logDir and copy includes env+Rust logs', (t) async {
      final tmp = Directory.systemTemp.createTempSync('sourin-sheet-log-');
      final originalOverride = AppLog.debugLogDirOverride;
      final originalSelector = FileSelectorPlatform.instance;
      final selector = _CancelSaveSelector();
      String? copiedText;

      AppLog.debugClear();
      AppLog.debugSetEnabled(true);
      AppLog.debugLogDirOverride = '${tmp.path}${Platform.pathSeparator}logs';
      ClipDownloader.debugSetDataDir(tmp.path);
      FileSelectorPlatform.instance = selector;
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          if (call.method == 'Clipboard.setData') {
            final args = call.arguments as Map<dynamic, dynamic>?;
            copiedText = args?['text'] as String?;
          }
          return null;
        },
      );

      addTearDown(() {
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
        FileSelectorPlatform.instance = originalSelector;
        ClipDownloader.debugSetDataDir(null);
        AppLog.debugClear();
        AppLog.debugLogDirOverride = originalOverride;
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      await t.runAsync(() async {
        final logPath = await AppLog.currentLogFilePath();
        await File(logPath).writeAsString(
          '2026-12-15 13:00:00.000 [streamproxy] rust-line url=https://u:p@sheet.example.invalid/a?token=sheetTok\n',
          flush: true,
        );
        AppLog.write('PLAY', 'dart-sheet-line');
        await AppLog.flush();
      });

      await t.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => t.binding.setSurfaceSize(null));

      await t.pumpWidget(_testHost(Stack(children: [_buildSheet()])));
      await t.pumpAndSettle();

      final exportChip = find.text('导出为文件');
      await t.scrollUntilVisible(
        exportChip,
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await t.pumpAndSettle();

      expect(find.text('导出为文件'), findsOneWidget);
      expect(find.text('复制到剪贴板'), findsOneWidget);
      expect(find.text('打开日志所在位置'), findsOneWidget);

      final beforeFiles = Directory(AppLog.debugLogDirOverride!)
          .listSync()
          .map((e) => e.path)
          .toSet();

      await t.tap(exportChip);
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await t.pumpAndSettle();

      expect(selector.getSaveLocationCalls, 1);
      expect(find.text('已取消'), findsOneWidget);
      final afterFiles = Directory(AppLog.debugLogDirOverride!)
          .listSync()
          .map((e) => e.path)
          .toSet();
      expect(
        afterFiles,
        beforeFiles,
        reason: '用户取消保存对话框时不得误往 AppLog.logDir() 写入新导出文件',
      );

      await t.tap(find.text('复制到剪贴板'));
      for (var i = 0; i < 20 && copiedText == null; i++) {
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await t.pump();
      }
      await t.pumpAndSettle();

      expect(copiedText, isNotNull);
      expect(copiedText, contains('Sourin 播放器日志导出'));
      expect(copiedText, contains('版本：'));
      expect(copiedText, contains('系统：'));
      expect(copiedText, contains('设备形态：'));
      expect(copiedText, contains('数据目录：'));
      expect(copiedText, contains('[streamproxy]'));
      expect(copiedText, contains('dart-sheet-line'));
      expect(copiedText, isNot(contains('sheetTok')));
    });
  });
}

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/app_log.dart';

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
}

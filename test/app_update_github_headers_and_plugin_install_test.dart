import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/app_update/app_update_controller.dart';
import 'package:sourin_spike/core/app_update/app_version.dart';
import 'package:sourin_spike/core/app_update/client.dart';
import 'package:sourin_spike/core/app_update/release.dart';
import 'package:sourin_spike/core/app_update/sha256.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/ui_prefs.dart';

const _api = 'https://api.github.com/repos/sourin-app/sourin/releases';
const _latest = '$_api/latest';
const _list = '$_api?per_page=20';
const _release =
    'https://github.com/sourin-app/sourin/releases/download/v2.0.0';
const _mirror = 'https://mirror.invalid/';
const _sums = '$_release/SHA256SUMS.txt';
const _ua = 'Sourin-App/1.4';
const _payload = 'inert-test-payload';
const _private = 'private-fixture-detail';

void main() {
  final controller = AppUpdateController.instance;
  late Directory tmp;
  late HttpServer bridge;
  final calls = <String>[];
  final headers = <Map<String, String>>[];
  final replies = <String, (int, String, ContentType)>{};
  final name = Platform.isWindows
      ? 'Sourin-Setup-2.0.0.exe'
      : 'sourin-macos.dmg';
  final package = '$_release/$name';
  final digest = sha256OfBytes(utf8.encode(_payload));
  final release = parseReleaseJson({
    'tag_name': 'v2.0.0',
    'assets': [
      {'name': name, 'browser_download_url': package, 'size': _payload.length},
    ],
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('sourin_update_replay_');
    ClipDownloader.debugSetDataDir(tmp.path);
    UiPrefs.debugResetForTest({
      'appupdate.route': 'mirror',
      'appupdate.customMirror': _mirror,
    });
    controller
      ..loadPrefs()
      ..debugResetAvailable()
      ..debugSetDownloadState(UpdateDownloadState.idle);
    AppLog.debugSetEnabled(false);
    AppLog.debugClear();
    AppVersion.debugSetForTest(
      const AppVersionInfo(version: '1.0.0', fromRelease: true),
    );
    replies.clear();
    calls.clear();
    headers.clear();
    bridge = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    bridge.listen((req) async {
      final url = calls[int.parse(req.uri.pathSegments.single)];
      final (status, body, type) =
          replies[url] ?? (500, _private, ContentType.text);
      req.response
        ..statusCode = status
        ..headers.contentType = type
        ..add(utf8.encode(body));
      await req.response.close();
    });
    // 只有 IPC 边界替换为回环端点，记录的 URL 永不交给外部网络栈。
    SourinCore.debugCallAsyncTransport = (command, args) async {
      expect(command, 'global_proxy_open_download');
      calls.add(args!['url'] as String);
      headers.add(Map<String, String>.from(args['headers'] as Map));
      return {'url': 'http://127.0.0.1:${bridge.port}/${calls.length - 1}'};
    };
  });

  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    await bridge.close(force: true);
    AppLog.debugClear();
    AppLog.debugSetEnabled(true);
    AppVersion.debugSetForTest(null);
    UiPrefs.debugResetForTest();
    ClipDownloader.debugSetDataDir(null);
    await tmp.delete(recursive: true);
  });

  test('镜像模式的正式版和预览版请求只到原 API，均带 UA 和 JSON Accept', () async {
    replies[_latest] = (200, '{"tag_name":"v2.0.0"}', ContentType.json);
    replies[_list] = (200, '[]', ContentType.json);
    expect((await controller.check(manual: true)).release?.tag, 'v2.0.0');
    controller.setIncludePrerelease(true);
    expect((await controller.check(manual: true)).checked, isTrue);
    expect(calls, [_latest, _list]);
    expect(
      headers,
      everyElement({
        'User-Agent': _ua,
        'Accept': 'application/vnd.github+json',
      }),
    );
  });

  for (final (status, message) in [
    (403, '限制'),
    (429, '频繁'),
    (502, '代理'),
    (504, '超时'),
  ]) {
    test('版本 API $status 分类提示，日志无正文且不回退到镜像', () async {
      replies[_latest] = (status, _private, ContentType.html);
      final result = await controller.check(manual: true);
      expect(result.checked, isFalse);
      expect(result.message, contains(message));
      expect(result.message, isNot(contains('$status')));
      expect(controller.lastCheckAt, isNull);
      expect(calls, [_latest]);
      final log = AppLog.lines.join();
      expect(log, contains('HTTP $status'));
      expect(log, isNot(contains(_private)));
    });
  }

  test('正式版 404 用原 API 列表确认，不把预览版当正式版', () async {
    replies[_latest] = (404, '', ContentType.json);
    replies[_list] = (
      200,
      '[{"tag_name":"v3.0.0-rc1","prerelease":true}]',
      ContentType.json,
    );
    final result = await controller.check(manual: true);
    expect(result.checked, isTrue);
    expect(result.release, isNull);
    expect(result.message, contains('正式版'));
    expect(controller.lastCheckAt, isNotNull);
    expect(calls, [_latest, _list]);
    replies[_list] = (200, '[{"tag_name":"v2.0.0"}]', ContentType.json);
    expect((await controller.check(manual: true)).release?.tag, 'v2.0.0');
  });

  test('API 返回 200 网页、非法 JSON 或错误结构时不冒充最新版', () async {
    for (final body in ['<html>$_private</html>', '{$_private', '[]']) {
      replies[_latest] = (200, body, ContentType.json);
      final result = await controller.check(manual: true);
      expect(result.checked, isFalse);
      expect(result.message, contains('读取异常'));
      expect(controller.lastCheckAt, isNull);
      expect(AppLog.lines.join(), isNot(contains(_private)));
    }
  });

  test('非回环端点拒绝直连，桥接异常不输出原文', () async {
    SourinCore.debugCallAsyncTransport = (_, _) async => {
      'url': 'https://updates.invalid/$_private',
    };
    var attemptedConnection = false;
    await HttpOverrides.runZoned(
      () async {
        expect((await controller.check(manual: true)).checked, isFalse);
      },
      createHttpClient: (_) {
        attemptedConnection = true;
        throw StateError('unexpected client');
      },
    );
    expect(attemptedConnection, isFalse);
    SourinCore.debugCallAsyncTransport = (_, _) async =>
        throw StateError(_private);
    final result = await controller.check(manual: true);
    expect(result.checked, isFalse);
    expect(result.message, isNot(contains(_private)));
    expect(AppLog.lines.join(), isNot(contains(_private)));
  });

  for (final type in [ContentType.html, ContentType.binary]) {
    test('镜像 200 ${type.mimeType} 错误页改走原包，校验表仅从原址取，均带 UA', () async {
      replies['$_mirror$package'] = (
        200,
        '  <!DOCTYPE html><html>$_private</html>',
        type,
      );
      replies[package] = (200, _payload, ContentType.binary);
      replies[_sums] = (200, '$digest  $name', ContentType.text);
      final dest = File('${tmp.path}/$name');
      await UpdateHttp(controller.route)
          .download(Uri.parse('$_mirror$package'), dest);
      expect(await dest.readAsString(), _payload);
      expect(
        await controller.verifySha256(dest, name, tag: release.tag),
        UpdateVerifyResult.ok,
      );
      expect(calls, ['$_mirror$package', package, _sums]);
      expect(headers, everyElement({'User-Agent': _ua}));
      expect(File('${dest.path}.part').existsSync(), isFalse);
      expect(AppLog.lines.join(), isNot(contains(_private)));
    });
  }

  test('镜像和原包均不可用：按原包状态提示且不留临时文件', () async {
    replies['$_mirror$package'] = (200, '<html>', ContentType.html);
    replies[package] = (429, _private, ContentType.text);
    final dest = File('${tmp.path}/$name');
    await expectLater(
      UpdateHttp(controller.route)
          .download(Uri.parse('$_mirror$package'), dest),
      throwsA(
        isA<UpdateNetworkException>().having(
          (e) => e.message,
          '提示',
          contains('频繁'),
        ),
      ),
    );
    expect(calls, ['$_mirror$package', package]);
    expect(dest.existsSync(), isFalse);
    expect(File('${dest.path}.part').existsSync(), isFalse);
  });

  for (final (status, expected) in [
    (403, UpdateVerifyResult.unverified),
    (429, UpdateVerifyResult.unverified),
    (502, UpdateVerifyResult.unverified),
    (404, UpdateVerifyResult.missingTable),
    (200, UpdateVerifyResult.mismatch),
  ]) {
    test('校验表 $status 不放行安装；只有暂时取不到时保留包', () async {
      replies[_sums] = (status, '<html>$_private</html>', ContentType.html);
      if (Platform.isMacOS || Platform.isWindows) {
        replies['$_mirror$package'] = (200, _payload, ContentType.binary);
        expect(await controller.downloadRelease(release), isNull);
        expect(controller.download.error, expected.errorMessage);
        expect(
          File('${tmp.path}/updates/$name').existsSync(),
          expected.keepFile,
        );
        expect(calls, ['$_mirror$package', _sums]);
      } else {
        final file = await File('${tmp.path}/$name').writeAsString(_payload);
        expect(
          await controller.verifySha256(file, name, tag: release.tag),
          expected,
        );
        expect(calls, [_sums]);
      }
    });
  }
}

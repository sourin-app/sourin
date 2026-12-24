import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/app_update/app_update_controller.dart';
import 'package:sourin_spike/core/app_update/client.dart';
import 'package:sourin_spike/core/app_update/install.dart';
import 'package:sourin_spike/core/app_update/release.dart';
import 'package:sourin_spike/core/app_update/route.dart';
import 'package:sourin_spike/core/assrt/archive.dart';
import 'package:sourin_spike/core/assrt/assrt_api.dart';
import 'package:sourin_spike/core/assrt/subtitle_store.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/dlna/dlna_http.dart';
import 'package:sourin_spike/core/dlna/referer_proxy.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/hls_download.dart';
import 'package:sourin_spike/ui/webhome/fm_bridge.dart';
import 'package:sourin_spike/ui/webhome/fm_net_request.dart';

const _lookupAny = InternetAddressType.any;

List<int> _le16(int v) => <int>[v & 0xFF, (v >> 8) & 0xFF];
List<int> _le32(int v) => <int>[
      v & 0xFF,
      (v >> 8) & 0xFF,
      (v >> 16) & 0xFF,
      (v >> 24) & 0xFF,
    ];

Uint8List _buildZip(
  List<({String name, List<int> data, int? declaredUncompSize})> entries, {
  bool deflate = false,
}) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  final offsets = <int>[];
  final crcs = <int>[];
  final comps = <List<int>>[];

  for (final e in entries) {
    final nameBytes = utf8.encode(e.name);
    final rawData = deflate ? ZLibEncoder(raw: true).convert(e.data) : e.data;
    final crc = crc32(e.data);
    final declaredSize = e.declaredUncompSize ?? e.data.length;
    offsets.add(out.length);
    crcs.add(crc);
    comps.add(rawData);

    final h = BytesBuilder();
    h.add(<int>[0x50, 0x4B, 0x03, 0x04]);
    h.add(<int>[20, 0]);
    h.add(<int>[0x00, 0x08]); // bit 11 UTF-8
    h.add(<int>[deflate ? 8 : 0, 0]);
    h.add(<int>[0, 0, 0, 0]);
    h.add(_le32(crc));
    h.add(_le32(rawData.length));
    h.add(_le32(declaredSize));
    h.add(_le16(nameBytes.length));
    h.add(<int>[0, 0]);
    h.add(nameBytes);
    h.add(rawData);
    out.add(h.takeBytes());
  }

  final cdStart = out.length;
  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    final nameBytes = utf8.encode(e.name);
    final declaredSize = e.declaredUncompSize ?? e.data.length;
    final c = BytesBuilder();
    c.add(<int>[0x50, 0x4B, 0x01, 0x02]);
    c.add(<int>[20, 0, 20, 0]);
    c.add(<int>[0x00, 0x08]);
    c.add(<int>[deflate ? 8 : 0, 0]);
    c.add(<int>[0, 0, 0, 0]);
    c.add(_le32(crcs[i]));
    c.add(_le32(comps[i].length));
    c.add(_le32(declaredSize));
    c.add(_le16(nameBytes.length));
    c.add(<int>[0, 0, 0, 0, 0, 0, 0, 0]);
    c.add(<int>[0, 0, 0, 0]);
    c.add(_le32(offsets[i]));
    c.add(nameBytes);
    central.add(c.takeBytes());
  }
  final cdBytes = central.takeBytes();
  out.add(cdBytes);
  out.add(<int>[
    0x50, 0x4B, 0x05, 0x06,
    0, 0, 0, 0,
    ..._le16(entries.length),
    ..._le16(entries.length),
    ..._le32(cdBytes.length),
    ..._le32(cdStart),
    0, 0,
  ]);
  return out.takeBytes();
}

Future<(int status, String body)> _rawHttpGet(
  int port,
  String rawRequestTarget, {
  String method = 'GET',
}) async {
  final sock = await Socket.connect(InternetAddress.loopbackIPv4, port);
  try {
    sock.write(
      '$method $rawRequestTarget HTTP/1.1\r\n'
      'Host: 127.0.0.1:$port\r\n'
      'Connection: close\r\n\r\n',
    );
    await sock.flush();
    final bytes = await sock.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    final text = utf8.decode(bytes, allowMalformed: true);
    final sep = text.indexOf('\r\n\r\n');
    final headerBlock = sep >= 0 ? text.substring(0, sep) : text;
    var body = sep >= 0 ? text.substring(sep + 4) : '';
    final headerLines = headerBlock.split('\r\n');
    final status = int.parse(headerLines.first.split(' ')[1]);
    final isChunked = headerLines.any(
      (h) => h.toLowerCase().startsWith('transfer-encoding:') &&
          h.toLowerCase().contains('chunked'),
    );
    if (isChunked) {
      body = _decodeChunkedBody(body);
    }
    return (status, body);
  } finally {
    await sock.close();
  }
}

String _decodeChunkedBody(String raw) {
  final out = StringBuffer();
  var i = 0;
  while (i < raw.length) {
    final lineEnd = raw.indexOf('\r\n', i);
    if (lineEnd < 0) break;
    final sizeHex = raw.substring(i, lineEnd).split(';').first.trim();
    final size = int.tryParse(sizeHex, radix: 16);
    if (size == null || size <= 0) break;
    final dataStart = lineEnd + 2;
    final dataEnd = dataStart + size;
    if (dataEnd > raw.length) break;
    out.write(raw.substring(dataStart, dataEnd));
    i = dataEnd + 2;
  }
  return out.toString();
}

final class _RedirectDialRouter extends IOOverrides {
  _RedirectDialRouter(this.ipToPort);

  final Map<String, int> ipToPort;
  final List<String> dialedIps = <String>[];
  final List<String> hostnameDials = <String>[];

  @override
  Future<ConnectionTask<Socket>> socketStartConnect(
    host,
    int port, {
    sourceAddress,
    int sourcePort = 0,
  }) {
    if (host is InternetAddress) {
      dialedIps.add(host.address);
      final targetPort = ipToPort[host.address] ?? port;
      return super.socketStartConnect(
        InternetAddress.loopbackIPv4,
        targetPort,
        sourceAddress: sourceAddress,
        sourcePort: sourcePort,
      );
    }
    if (host is String) {
      hostnameDials.add(host);
    }
    return super.socketStartConnect(
      host,
      port,
      sourceAddress: sourceAddress,
      sourcePort: sourcePort,
    );
  }
}

void main() {
  group('P0-7 + P2-6: DLNA MediaProxy 代理安全与日志脱敏', () {
    test('resolveSameOriginRelative 拒绝协议绝对地址、协议相对地址与跨源路径', () {
      final base = Uri.parse('https://cdn.example.com:8443/vod/play/index.m3u8');
      expect(
        resolveSameOriginRelative('seg1.ts?part=1', base)?.toString(),
        'https://cdn.example.com:8443/vod/play/seg1.ts?part=1',
      );
      expect(
        resolveSameOriginRelative('http://127.0.0.1:8080/admin', base),
        isNull,
      );
      expect(
        resolveSameOriginRelative('https://evil.example.org/secret', base),
        isNull,
      );
      expect(resolveSameOriginRelative('//evil.example.org/x', base), isNull);
      expect(resolveSameOriginRelative('/root-path.ts', base), isNull);
      expect(resolveSameOriginRelative('javascript:alert(1)', base), isNull);
      expect(resolveSameOriginRelative('a\\b.ts', base), isNull);
    });

    test('redactUrlForLog 剥离 userinfo 与 query/fragment 敏感参数', () {
      expect(
        redactUrlForLog('https://alice:pw123@media.example.com:8443/p/1.ts?token=secret&sig=abc#frag'),
        'https://media.example.com:8443/p/1.ts?<redacted>',
      );
      expect(
        redactUrlForLog('http://127.0.0.1:9000/s/tok/seg.ts'),
        'http://127.0.0.1:9000/s/tok/seg.ts',
      );
    });

    test('无 token / 错 token / 未登记端口的 /x/ 均返回 403；合法 token+白名单端口可中转且日志脱敏', () async {
      final logs = <String>[];
      final coreSrv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final unlistedSrv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var unlistedHits = 0;

      coreSrv.listen((req) async {
        if (req.uri.path == '/s/tok/index.m3u8') {
          req.response
            ..statusCode = 200
            ..headers.set('content-type', 'application/vnd.apple.mpegurl')
            ..write(
              '#EXTM3U\n'
              '#EXTINF:4.0,\n'
              'http://127.0.0.1:${coreSrv.port}/p/seg1.ts?sign=TOPSECRET_QUERY_VAL\n',
            );
          await req.response.close();
          return;
        }
        req.response
          ..statusCode = 200
          ..headers.set('content-type', 'video/mp2t')
          ..write('SEG_OK:${req.uri.path}?${req.uri.query}');
        await req.response.close();
      });

      unlistedSrv.listen((req) async {
        unlistedHits++;
        req.response
          ..statusCode = 200
          ..write('INTERNAL_SECRET');
        await req.response.close();
      });

      final proxy = MediaProxy(onLog: logs.add);
      try {
        final proxyUrl = await proxy.register(
          'http://127.0.0.1:${coreSrv.port}/s/tok/index.m3u8?auth=SECRET_REG_TOKEN',
        );
        final loopToken = proxy.loopbackToken;
        expect(loopToken, isNotNull);
        expect(loopToken!.length, greaterThanOrEqualTo(16));
        expect(proxy.allowedLoopbackPorts, contains(coreSrv.port));
        expect(proxy.allowedLoopbackPorts, isNot(contains(unlistedSrv.port)));

        // 1. 旧格式无 token：403
        final (sOld, _) = await _rawHttpGet(
          proxy.port,
          '/$kLoopPrefix/${coreSrv.port}/p/seg1.ts',
        );
        expect(sOld, HttpStatus.forbidden);

        // 2. 错误 token：403
        final (sBadTok, _) = await _rawHttpGet(
          proxy.port,
          '/$kLoopPrefix/wrong-token-value/${coreSrv.port}/p/seg1.ts',
        );
        expect(sBadTok, HttpStatus.forbidden);

        // 3. 正确 token 但未登记端口：403 且绝不打到未登记服务
        final (sUnlisted, _) = await _rawHttpGet(
          proxy.port,
          '/$kLoopPrefix/$loopToken/${unlistedSrv.port}/secret',
        );
        expect(sUnlisted, HttpStatus.forbidden);
        expect(unlistedHits, 0);

        // 4. 拉取改写后的 m3u8，确认其中携带 loopToken 并能通过改写地址拿到分片
        final proxyUri = Uri.parse(proxyUrl);
        final (sM3u8, m3u8Body) = await _rawHttpGet(proxy.port, proxyUri.path);
        expect(sM3u8, HttpStatus.ok);
        expect(m3u8Body, contains('/$kLoopPrefix/$loopToken/${coreSrv.port}/p/seg1.ts'));

        final segLine = m3u8Body
            .split('\n')
            .firstWhere((l) => l.contains('/$kLoopPrefix/$loopToken/'));
        final segUri = Uri.parse(segLine.trim());
        final (sSeg, segBody) = await _rawHttpGet(
          proxy.port,
          '${segUri.path}?${segUri.query}',
        );
        expect(sSeg, HttpStatus.ok);
        expect(segBody, 'SEG_OK:/p/seg1.ts?sign=TOPSECRET_QUERY_VAL');

        // 5. P2-6 日志中不得出现注册和转发 URL 中的敏感 query 参数
        final joinedLogs = logs.join('\n');
        expect(joinedLogs, isNot(contains('SECRET_REG_TOKEN')));
        expect(joinedLogs, isNot(contains('TOPSECRET_QUERY_VAL')));
      } finally {
        await proxy.stop();
        await coreSrv.close(force: true);
        await unlistedSrv.close(force: true);
      }
    });

    test('/m/<token>/ 拒绝跨源子路径注入；跨源重定向剥离 Cookie/Authorization/Referer', () async {
      final originSrv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final crossSrv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final receivedCrossHeaders = <String, String>{};
      var crossHits = 0;

      originSrv.listen((req) async {
        if (req.uri.path == '/vod/redirect.mp4') {
          req.response
            ..statusCode = HttpStatus.found
            ..headers.set(
              HttpHeaders.locationHeader,
              'http://127.0.0.1:${crossSrv.port}/final.mp4',
            );
          await req.response.close();
          return;
        }
        req.response
          ..statusCode = 200
          ..headers.set('content-type', 'video/mp2t')
          ..write('ORIGIN_OK:${req.uri.path}');
        await req.response.close();
      });

      crossSrv.listen((req) async {
        crossHits++;
        req.headers.forEach((k, v) {
          receivedCrossHeaders[k.toLowerCase()] = v.join(', ');
        });
        req.response
          ..statusCode = 200
          ..headers.set('content-type', 'video/mp4')
          ..write('CROSS_OK');
        await req.response.close();
      });

      final proxy = MediaProxy();
      try {
        final proxyUrl = await proxy.register(
          'http://127.0.0.1:${originSrv.port}/vod/redirect.mp4',
          headers: const {
            'Cookie': 'sid=TOP_SECRET_COOKIE',
            'Authorization': 'Bearer SECRET_AUTH_TOKEN',
            'Proxy-Authorization': 'Basic SECRET_PROXY_AUTH',
            'Referer': 'https://origin.example.com/private',
            'User-Agent': 'SourinTestUA/1.0',
          },
        );
        final tokenPath = Uri.parse(proxyUrl).path;

        // 跨源绝对 URL 注入：必须 403 且不能命中 crossSrv
        final (sAbs, _) = await _rawHttpGet(
          proxy.port,
          '$tokenPath/http://127.0.0.1:${crossSrv.port}/steal',
        );
        expect(sAbs, HttpStatus.forbidden);

        // 双斜杠协议相对注入：必须 403 且不能命中 crossSrv
        final (sProtoRel, _) = await _rawHttpGet(
          proxy.port,
          '$tokenPath///127.0.0.1:${crossSrv.port}/steal',
        );
        expect(sProtoRel, HttpStatus.forbidden);
        expect(crossHits, 0);

        // 同源相对子路径：允许通过
        final (sRel, relBody) = await _rawHttpGet(proxy.port, '$tokenPath/seg2.ts');
        expect(sRel, HttpStatus.ok);
        expect(relBody, 'ORIGIN_OK:/vod/seg2.ts');

        // 触发跨源 302 重定向：允许到达但敏感头必须被剥离，普通 UA 保留
        final (sRedir, redirBody) = await _rawHttpGet(proxy.port, tokenPath);
        expect(sRedir, HttpStatus.ok);
        expect(redirBody, 'CROSS_OK');
        expect(receivedCrossHeaders.containsKey('cookie'), isFalse);
        expect(receivedCrossHeaders.containsKey('authorization'), isFalse);
        expect(receivedCrossHeaders.containsKey('proxy-authorization'), isFalse);
        expect(receivedCrossHeaders.containsKey('referer'), isFalse);
        expect(receivedCrossHeaders['user-agent'], 'SourinTestUA/1.0');
      } finally {
        await proxy.stop();
        await originSrv.close(force: true);
        await crossSrv.close(force: true);
      }
    });
  });

  group('P0-10: 应用更新资产路径校验、.bak 安全替换与安装校验', () {
    test('isValidReleaseAssetName / parseReleaseJson / resolveUpdateAssetPath 拦截恶意资产名', () {
      expect(isValidReleaseAssetName('Sourin-Setup-1.5.0.exe'), isTrue);
      expect(isValidReleaseAssetName('sourin-macos-v1.5.0.dmg'), isTrue);
      expect(isValidReleaseAssetName('sourin-android-arm64-v1.5.0.apk'), isTrue);

      for (final bad in const [
        '',
        '.',
        '..',
        '../evil.exe',
        r'..\evil.exe',
        'sub/file.exe',
        r'sub\file.exe',
        '.hidden.exe',
        'trailing.',
        'CON.exe',
        'nul',
        'COM1.dmg',
        'bad name.exe',
        'a..b.exe',
      ]) {
        expect(isValidReleaseAssetName(bad), isFalse, reason: 'bad=$bad');
      }

      final parsed = parseReleaseJson({
        'tag_name': 'v2.0.0',
        'assets': [
          {
            'name': '../escaped.exe',
            'size': 1024,
            'browser_download_url': 'https://example.org/escaped.exe',
          },
          {
            'name': 'Sourin-Setup-2.0.0.exe',
            'size': 2048,
            'browser_download_url': 'https://example.org/Sourin-Setup-2.0.0.exe',
          },
        ],
      });
      expect(parsed.assets.map((e) => e.name), ['Sourin-Setup-2.0.0.exe']);

      expect(resolveUpdateAssetPath('/tmp/app/updates', '../evil.exe'), isNull);
      expect(
        resolveUpdateAssetPath('/tmp/app/updates', 'Sourin-Setup-2.0.0.exe'),
        '/tmp/app/updates${Platform.pathSeparator}Sourin-Setup-2.0.0.exe',
      );
    });

    test('AppUpdateController.downloadRelease 拒绝构造的恶意 ReleaseAsset 名并停止写盘', () async {
      final ctrl = AppUpdateController.instance;
      const malicious = ReleaseInfo(
        tag: 'v9.9.9',
        name: 'v9.9.9',
        notes: '',
        assets: [
          ReleaseAsset(
            name: '../../escape.exe',
            size: 100,
            url: 'https://example.org/escape.exe',
            browserUrl: 'https://example.org/escape.exe',
          ),
          ReleaseAsset(
            name: '../../escape.dmg',
            size: 100,
            url: 'https://example.org/escape.dmg',
            browserUrl: 'https://example.org/escape.dmg',
          ),
          ReleaseAsset(
            name: '../../escape.apk',
            size: 100,
            url: 'https://example.org/escape.apk',
            browserUrl: 'https://example.org/escape.apk',
          ),
        ],
        prerelease: false,
        htmlUrl: '',
        publishedAt: null,
      );
      try {
        final out = await ctrl.downloadRelease(malicious);
        expect(out, isNull);
        expect(ctrl.download.error, contains('文件名异常'));
      } finally {
        ctrl.debugSetDownloadState(UpdateDownloadState.idle);
      }
    });

    test('UpdateHttp.download 拒绝非法目标名', () async {
      final tmp = await Directory.systemTemp.createTemp('sourin_upd_p010_');
      try {
        final http = UpdateHttp(const UpdateRouteConfig());
        await expectLater(
          () => http.download(
            Uri.parse('https://example.org/file.exe'),
            File('${tmp.path}${Platform.pathSeparator}..${Platform.pathSeparator}evil.exe'),
          ),
          throwsA(isA<UpdateNetworkException>()),
        );
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('InstallLaunch.validateInstallFile 拒绝目录穿越、非预期目录与缺失文件', () async {
      final tmp = await Directory.systemTemp.createTemp('sourin_inst_p010_');
      final updatesDir = await Directory('${tmp.path}/updates').create();
      final outsideFile = File('${tmp.path}/outside.dmg')..writeAsStringSync('x');
      final insideFile = File('${updatesDir.path}/sourin-macos-v1.5.0.dmg')
        ..writeAsStringSync('dmg');
      try {
        expect(
          InstallLaunch.validateInstallFile(
            File('${updatesDir.path}/../outside.dmg'),
            expectedUpdatesDir: updatesDir,
          ),
          isNotNull,
        );
        expect(
          InstallLaunch.validateInstallFile(
            outsideFile,
            expectedUpdatesDir: updatesDir,
          ),
          isNotNull,
        );
        expect(
          InstallLaunch.validateInstallFile(
            File('${updatesDir.path}/missing.dmg'),
            expectedUpdatesDir: updatesDir,
          ),
          isNotNull,
        );
        expect(
          InstallLaunch.validateInstallFile(
            insideFile,
            expectedUpdatesDir: updatesDir,
          ),
          isNull,
        );
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  });

  group('P1-18 Dart 侧: 字幕 ZIP Bomb/穿越、文件名、安全替换、HLS UTF-8 与 webHome 重定向', () {
    test('readZipEntries 拒绝路径穿越、条目超限与 Zip Bomb（含伪造声明长度）', () {
      // 1. 路径穿越条目
      final traversalZip = _buildZip([
        (name: '../evil.srt', data: utf8.encode('1\n00:00:00,000 --> 00:00:01,000\nhi\n'), declaredUncompSize: null),
      ]);
      expect(
        () => readZipEntries(traversalZip),
        throwsA(isA<AssrtException>()),
      );

      // 2. 绝对路径条目
      final absZip = _buildZip([
        (name: '/etc/passwd.srt', data: utf8.encode('x'), declaredUncompSize: null),
      ]);
      expect(
        () => readZipEntries(absZip),
        throwsA(isA<AssrtException>()),
      );

      // 3. 条目数量超限
      final tooMany = List.generate(
        kMaxZipEntries + 1,
        (i) => (name: 's$i.srt', data: <int>[65], declaredUncompSize: null),
      );
      expect(
        () => readZipEntries(_buildZip(tooMany)),
        throwsA(isA<AssrtException>()),
      );

      // 4. 高压缩比 Zip Bomb（512 KiB 零字节 deflate 后仅几百字节，比率 > 100:1），
      //    即使伪造中央目录 uncompSize=1024 也会在流式解压中实时拦截。
      final bombData = Uint8List(512 * 1024);
      final fakeHeaderBombZip = _buildZip(
        [(name: 'bomb.srt', data: bombData, declaredUncompSize: 1024)],
        deflate: true,
      );
      expect(
        () => readZipEntries(fakeHeaderBombZip),
        throwsA(isA<AssrtException>()),
      );

      // 5. 正常合法字幕 zip 依然成功解压
      final okData = utf8.encode('1\n00:00:00,000 --> 00:00:02,000\n你好字幕\n');
      final okZip = _buildZip(
        [(name: 'ep01.zh.srt', data: okData, declaredUncompSize: null)],
        deflate: true,
      );
      final extracted = readZipEntries(okZip);
      expect(extracted.length, 1);
      expect(extracted.first.name, 'ep01.zh.srt');
      expect(extracted.first.crcOk, isTrue);
      expect(utf8.decode(extracted.first.bytes), contains('你好字幕'));
    });

    test('SubtitleStore.safeFileName 与 ClipDownloader.safeName 拦截 Windows 保留名、尾点与超长扩展名崩溃', () {
      // 超长扩展名（原 120 - ext.length 会为负触发 RangeError）
      final hugeExt = 'a.${'x' * 150}';
      final cleanedHuge = SubtitleStore.safeFileName(hugeExt);
      expect(cleanedHuge.length, lessThanOrEqualTo(120));
      expect(cleanedHuge, isNotEmpty);

      for (final reserved in const ['CON', 'con.srt', 'NUL.ass', 'COM1', 'LPT9.vtt', 'prn.txt']) {
        final subName = SubtitleStore.safeFileName(reserved);
        expect(subName.startsWith('_'), isTrue, reason: 'subtitle reserved=$reserved -> $subName');
        final clipName = ClipDownloader.safeName(reserved);
        expect(clipName.startsWith('_'), isTrue, reason: 'clip reserved=$reserved -> $clipName');
      }

      // 尾随点/空格清理与普通中文保留
      expect(SubtitleStore.safeFileName('第01集.srt...  '), '第01集.srt');
      expect(ClipDownloader.safeName('三体 第01集.ts... '), '三体 第01集.ts');
      expect(ClipDownloader.safeName('...'), 'clip.bin');
      expect(SubtitleStore.safeFileName('...'), 'subtitle.srt');
    });

    test('ClipDownloader.replaceFileWithBackup 正常覆盖并清理 .bak，源缺失时回滚旧目标', () async {
      final tmp = await Directory.systemTemp.createTemp('sourin_bak_');
      try {
        final target = File('${tmp.path}/video.ts')..writeAsStringSync('OLD_DATA');
        final part = File('${tmp.path}/video.ts.part')..writeAsStringSync('NEW_DATA');

        await ClipDownloader.replaceFileWithBackup(part, target);
        expect(target.readAsStringSync(), 'NEW_DATA');
        expect(File('${target.path}.bak').existsSync(), isFalse);
        expect(part.existsSync(), isFalse);

        // 模拟 rename 失败（source 不存在）：旧目标必须自动回滚保留
        final missingPart = File('${tmp.path}/missing.part');
        await expectLater(
          () => ClipDownloader.replaceFileWithBackup(missingPart, target),
          throwsA(isA<FileSystemException>()),
        );
        expect(target.existsSync(), isTrue);
        expect(target.readAsStringSync(), 'NEW_DATA');
        expect(File('${target.path}.bak').existsSync(), isFalse);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('HlsDownloader 正确以 UTF-8 解码含中文 URI 的 m3u8 清单并完成下载', () async {
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tmp = await Directory.systemTemp.createTemp('sourin_hls_utf8_');
      srv.listen((req) async {
        final decodedPath = Uri.decodeComponent(req.uri.path);
        if (decodedPath == '/index.m3u8') {
          const m3u8 = '#EXTM3U\n'
              '#EXT-X-TARGETDURATION:4\n'
              '#EXTINF:4.0,\n'
              '分片一.ts\n'
              '#EXT-X-ENDLIST\n';
          req.response
            ..statusCode = 200
            ..headers.set('content-type', 'application/vnd.apple.mpegurl; charset=utf-8')
            ..add(utf8.encode(m3u8));
          await req.response.close();
          return;
        }
        if (decodedPath == '/分片一.ts') {
          req.response
            ..statusCode = 200
            ..add(<int>[1, 2, 3, 4, 5, 6, 7, 8]);
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      try {
        final res = await HlsDownloader.download(
          url: 'http://127.0.0.1:${srv.port}/index.m3u8',
          intoDir: tmp.path,
          fileName: '中文剧集.ts',
        );
        expect(res.bytes, 8);
        expect(res.segments, 1);
        expect(File(res.path).readAsBytesSync(), <int>[1, 2, 3, 4, 5, 6, 7, 8]);
      } finally {
        await srv.close(force: true);
        await tmp.delete(recursive: true);
      }
    });

    test('fmNetRequest 拦截 302 重定向至 127.0.0.1 / 内网域名，跨源重定向剥离 Cookie/Authorization', () async {
      final srvA = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final srvB = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final srvInternal = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var internalHits = 0;
      final srvBHeaders = <String, String>{};
      String? srvBMethod;

      srvA.listen((req) async {
        if (req.uri.path == '/redir-loopback') {
          req.response
            ..statusCode = HttpStatus.found
            ..headers.set(
              HttpHeaders.locationHeader,
              'http://127.0.0.1:${srvInternal.port}/secret',
            );
          await req.response.close();
          return;
        }
        if (req.uri.path == '/redir-dns-internal') {
          req.response
            ..statusCode = HttpStatus.found
            ..headers.set(
              HttpHeaders.locationHeader,
              'http://internal.example.com/secret',
            );
          await req.response.close();
          return;
        }
        if (req.uri.path == '/redir-public') {
          req.response
            ..statusCode = HttpStatus.found
            ..headers.set(
              HttpHeaders.locationHeader,
              'http://public-b.example.com/final',
            );
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      srvB.listen((req) async {
        srvBMethod = req.method;
        req.headers.forEach((k, v) {
          srvBHeaders[k.toLowerCase()] = v.join(', ');
        });
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.text
          ..write('PUBLIC_B_OK');
        await req.response.close();
      });

      srvInternal.listen((req) async {
        internalHits++;
        req.response
          ..statusCode = 200
          ..write('INTERNAL_LEAK');
        await req.response.close();
      });

      final router = _RedirectDialRouter({
        '1.1.1.1': srvA.port,
        '8.8.4.4': srvB.port,
      });

      Future<List<InternetAddress>> fakeLookup(
        String host, {
        InternetAddressType type = _lookupAny,
      }) async {
        return switch (host) {
          'public-a.example.com' => [InternetAddress('1.1.1.1')],
          'public-b.example.com' => [InternetAddress('8.8.4.4')],
          'internal.example.com' => [InternetAddress('192.168.1.10')],
          _ => [InternetAddress('127.0.0.1')],
        };
      }

      try {
        // 1. 302 指向 127.0.0.1 字面量：拒绝且 0 命中内网服务
        final r1 = await IOOverrides.runWithIOOverrides(
          () => fmNetRequest(
            const FmNetRequest(
              url: 'http://public-a.example.com/redir-loopback',
              method: 'GET',
              headers: {},
            ),
            lookup: fakeLookup,
          ),
          router,
        );
        expect(r1, containsPair('error', 'target-not-allowed'));
        expect(internalHits, 0);

        // 2. 302 指向域名但 DNS 解析到内网 IP：拒绝且不拨内网 IP
        final r2 = await IOOverrides.runWithIOOverrides(
          () => fmNetRequest(
            const FmNetRequest(
              url: 'http://public-a.example.com/redir-dns-internal',
              method: 'GET',
              headers: {},
            ),
            lookup: fakeLookup,
          ),
          router,
        );
        expect(r2, containsPair('error', 'target-not-allowed'));
        expect(router.dialedIps, isNot(contains('192.168.1.10')));

        // 3. 302 指向另一合法公网源（POST 应转 GET，且跨源剥离 Cookie/Authorization）
        final r3 = await IOOverrides.runWithIOOverrides(
          () => fmNetRequest(
            const FmNetRequest(
              url: 'http://public-a.example.com/redir-public',
              method: 'POST',
              headers: {
                'Cookie': 'sid=WEBHOME_SECRET_COOKIE',
                'Authorization': 'Bearer WEBHOME_SECRET_TOKEN',
                'X-Custom': 'keep-me',
              },
              body: 'payload',
            ),
            lookup: fakeLookup,
          ),
          router,
        );
        expect(r3, containsPair('status', 200));
        expect(r3['body'], 'PUBLIC_B_OK');
        expect(srvBMethod, 'GET');
        expect(srvBHeaders.containsKey('cookie'), isFalse);
        expect(srvBHeaders.containsKey('authorization'), isFalse);
        expect(srvBHeaders['x-custom'], 'keep-me');
        expect(router.hostnameDials, isEmpty);
      } finally {
        await srvA.close(force: true);
        await srvB.close(force: true);
        await srvInternal.close(force: true);
      }
    });
  });

  group('P2-6 Dart 侧: ffi.dart 诊断与流式异常日志脱敏', () {
    test('redactFfiDiagnostic 遮蔽 URL 凭据/query、Bearer 与敏感键值，ffi.dart 不再直接调用裸 print', () {
      final redacted = redactFfiDiagnostic(
        'failed https://u:pass123@api.example.com/v1?token=abc999&sig=xyz '
        'Authorization: Bearer MY_JWT_TOKEN cookie=SID_SECRET\n#0 stack line',
      );
      expect(redacted, isNot(contains('pass123')));
      expect(redacted, isNot(contains('abc999')));
      expect(redacted, isNot(contains('MY_JWT_TOKEN')));
      expect(redacted, isNot(contains('SID_SECRET')));
      expect(redacted, isNot(contains('\n')));
      expect(redacted, contains('https://api.example.com/v1?<redacted>'));

      final ffiSource = File('lib/core/ffi.dart').readAsStringSync();
      expect(RegExp(r'\bprint\s*\(').hasMatch(ffiSource), isFalse);
    });

    test('userErrorText 输出到 debugPrint 的日志已脱敏', () {
      final captured = <String>[];
      final saved = debugPrint;
      debugPrint = (String? msg, {int? wrapWidth}) {
        if (msg != null) captured.add(msg);
      };
      try {
        final text = userErrorText(
          StateError('boom https://user:pw@host.example/a?token=LEAK_ME'),
        );
        expect(text, '操作没有完成，请稍后重试');
        final joined = captured.join('\n');
        expect(joined, isNot(contains('LEAK_ME')));
        expect(joined, isNot(contains('user:pw')));
      } finally {
        debugPrint = saved;
      }
    });
  });
}

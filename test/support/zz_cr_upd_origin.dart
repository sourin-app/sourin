import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/ffi.dart';

/// 仅替换本机桥的 IPC；HTTP、文件和校验仍用真实实现，禁止访问回环外的地址。
void useLoopbackUpdateBridge() {
  final previous = SourinCore.debugCallAsyncTransport;
  SourinCore.debugCallAsyncTransport = (command, args) async {
    expect(command, 'global_proxy_open_download');
    final url = Uri.parse(args!['url'] as String);
    expect(InternetAddress.tryParse(url.host)?.isLoopback, isTrue);
    return {'url': url.toString()};
  };
  addTearDown(() => SourinCore.debugCallAsyncTransport = previous);
}

class UpdateFixtureHeaders implements HttpHeaders {
  @override
  ContentType get contentType => ContentType.binary;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected HTTP headers call: ${invocation.memberName}');
}

/// 测试用的回环 HTTP 源站。
///
/// 可信源与镜像使用独立 IPv6 回环端口，分别记录请求路径。
class TestOrigin {
  TestOrigin._(this.server, this._bodies);

  final HttpServer server;
  final Map<String, List<int>> _bodies;

  /// 按 path 记下所有收到的请求（`/pkg` 这种，不含 query）。
  final List<String> hits = [];

  /// 端口**必须在 close 之前读**：server 关掉后 dart:io 的 `HttpServer.port`
  /// 会抛 `HttpServer is not bound to a socket`。
  int get port => server.port;

  /// 形如 `http://[::1]:<port>` 的基址。
  String get base => 'http://[' + InternetAddress.loopbackIPv6.address + ']:' + port.toString();

  static Future<TestOrigin> start(Map<String, List<int>> bodies) async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv6, 0);
    final o = TestOrigin._(s, Map<String, List<int>>.from(bodies));
    s.listen((req) async {
      o.hits.add(req.uri.path);
      final body = o._bodies[req.uri.path];
      final r = req.response;
      if (body == null) {
        r.statusCode = 404;
        r.headers.contentType = ContentType.binary;
        final e = utf8.encode('no route: ' + req.uri.path);
        r.headers.contentLength = e.length;
        r.add(e);
        await r.close();
        return;
      }
      r.statusCode = 200;
      r.headers.contentType = ContentType.binary;
      r.headers.contentLength = body.length;
      r.add(body);
      await r.close();
    });
    return o;
  }

  /// 换掉某个 path 的应答（同一端口上扮演两个源：可信源 / 被控镜像）。
  void serve(String path, List<int> body) => _bodies[path] = body;

  Future<void> stop() async {
    try {
      await server.close(force: true);
    } catch (_) {}
  }
}

// ═══════════════════════════════════════════════════════════════════════
//  非媒体预检门禁（T4-I，2026-10-31）
// ═══════════════════════════════════════════════════════════════════════
//
// # 覆盖面（lead 四分支要求）
// ```text
// ① 直通（明显媒体 / 二进制应答）          ⇒ keep，零网络
// ② JSON 解析接口信封 ⇒ 换地址；HTML 刮出 m3u8 ⇒ 换地址
// ③ 人话错误（纯 HTML 页/分享页）          ⇒ fail
// 证红：把预检短路（debugShortCircuitNonMediaPrecheck = true）⇒ ②③ 用例必须红
// ```
// 夹具全是 127.0.0.1 本地 HttpServer 假上游 + 假头，不碰真网。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/ui/player/nonmedia_guard.dart';

Future<HttpServer> _spawn(Future<void> Function(HttpRequest) handler) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    try {
      await handler(req);
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  });
  return server;
}

void main() {
  tearDown(() {
    debugShortCircuitNonMediaPrecheck = false;
    nonMediaPrecheckClock = DateTime.now;
    clearNonMediaPrecheckCache();
  });

  // ── 纯函数：判据本身必须站得住 ──────────────────────────────────────

  test('pathHasMediaExt：明显媒体直通；页面/解析接口不算', () {
    expect(pathHasMediaExt('https://x.com/a/index.m3u8?sign=1&t=2'), isTrue);
    expect(pathHasMediaExt('https://x.com/a/b.MP4'), isTrue);
    expect(pathHasMediaExt('https://www.iqiyi.com/v_1wc7muawbrc.html'), isFalse);
    expect(
      pathHasMediaExt('https://api.nbyjson.top:7788/api/?key=K&url=NBY-X%7Cs'),
      isFalse,
    );
  });

  test('envelopeUrlOf：顶层 url / data.url 都认；非 http(s)/空/非 JSON 不认', () {
    const body = '{"code":200,"playVodId":76902,'
        '"url":"http://43.248.96.62:9090/nby/m3u8/getM3u8?name=x","From":"","UA":"Mozilla"}';
    expect(
      envelopeUrlOf(body),
      'http://43.248.96.62:9090/nby/m3u8/getM3u8?name=x',
    );
    expect(envelopeUrlOf('{"code":1,"data":{"url":"https://x.com/a.m3u8"}}'),
        'https://x.com/a.m3u8');
    expect(envelopeUrlOf('{"code":200,"url":""}'), isNull);
    expect(envelopeUrlOf('{"code":200,"url":"base64blob"}'), isNull);
    expect(envelopeUrlOf('not json at all'), isNull);
  });

  test('extractM3u8FromHtml：引号里的直链/相对地址；无引号不认', () {
    expect(
      extractM3u8FromHtml(
        '<html><script>var u = "https://cdn.example.com/hls/index.m3u8";</script></html>',
      ),
      'https://cdn.example.com/hls/index.m3u8',
    );
    expect(
      extractM3u8FromHtml(
        "<body data-v='/hls/x.m3u8'>",
        pageUrl: 'https://page.example.com/play/1.html',
      ),
      'https://page.example.com/hls/x.m3u8',
    );
    expect(
      extractM3u8FromHtml(
        '<video src="http://cdn.test/hls/index.m3u8"></video>',
        pageUrl: 'https://page.example.com/play/1.html',
      ),
      'http://cdn.test/hls/index.m3u8',
    );
    expect(
      extractM3u8FromHtml(
        '<video src="//cdn.test/hls/index.m3u8"></video>',
        pageUrl: 'http://page.example.com/play/1.html',
      ),
      'https://cdn.test/hls/index.m3u8',
    );
    expect(
      extractM3u8FromHtml('请下载客户端观看 https://x.com/a.m3u8 直接裸串'),
      isNull,
    );
  });

  test('decideFromFetch 分支①④：视频应答 keep；JSON 非信封 keep', () {
    expect(
      decideFromFetch(status: 200, contentType: 'video/mp4', body: null).isKeep,
      isTrue,
    );
    expect(
      decideFromFetch(status: 200, contentType: 'application/octet-stream', body: null)
          .isKeep,
      isTrue,
    );
    expect(
      decideFromFetch(status: 200, contentType: 'application/json', body: '{"code":1}')
          .isKeep,
      isTrue,
    );
  });

  test('decideFromFetch 分支②：JSON 信封 ⇒ 换地址；HTML 刮出 m3u8 ⇒ 换地址', () {
    final viaJson = decideFromFetch(
      status: 200,
      contentType: 'application/json; charset=utf-8',
      body: '{"code":200,"url":"http://43.248.96.62:9090/nby/m3u8/getM3u8?name=x"}',
    );
    expect(viaJson.url, 'http://43.248.96.62:9090/nby/m3u8/getM3u8?name=x');
    expect(viaJson.error, isNull);

    final viaHtml = decideFromFetch(
      status: 200,
      contentType: 'text/html',
      body: '<script>var u = "https://cdn.example.com/hls/i.m3u8";</script>',
    );
    expect(viaHtml.url, 'https://cdn.example.com/hls/i.m3u8');
  });

  test('decideFromFetch 分支③：纯 HTML 页/分享页 ⇒ 人话错误（不再"格式解不了"）', () {
    final d = decideFromFetch(
      status: 200,
      contentType: 'text/html; charset=utf-8',
      body: '<!doctype html><html><body>请下载客户端观看</body></html>',
    );
    expect(d.url, isNull);
    expect(d.error, isNotNull);
    expect(d.error, contains('网页'));
    expect(d.error, contains('媒体流'));
    expect(d.error, isNot(contains('网盘账号')));
  });

  // ── 异步：本地假上游，全链路（含头传递） ────────────────────────────

  test('预检②：解析接口信封 ⇒ 换真流地址，且候选自带头真的发出去了', () async {
    String? seenReferer;
    String? seenUa;
    final streamServer = await _spawn((req) async {
      req.response.headers.contentType =
          ContentType('application', 'vnd.apple.mpegurl');
      req.response.write('#EXTM3U\n#EXT-X-TARGETDURATION:7\n');
      await req.response.close();
    });
    addTearDown(streamServer.close);
    final realUrl = 'http://127.0.0.1:${streamServer.port}/real/index.m3u8';

    final parserServer = await _spawn((req) async {
      seenReferer = req.headers.value('referer');
      seenUa = req.headers.value(HttpHeaders.userAgentHeader);
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'code': 200, 'url': realUrl}));
      await req.response.close();
    });
    addTearDown(parserServer.close);

    final check = await precheckNonMedia(
      'http://127.0.0.1:${parserServer.port}/api/?key=K&url=NBY-X%7Cs',
      const {'Referer': 'https://up.example/', 'User-Agent': 'TestUA/1.0'},
    );

    expect(check.error, isNull);
    expect(check.url, realUrl, reason: '★ 信封里的真流地址要替换进起播');
    expect(seenReferer, 'https://up.example/',
        reason: '★ 候选自带的 Referer 必须随预检 GET 发出去');
    expect(seenUa, 'TestUA/1.0',
        reason: '★ 候选自带的 User-Agent 必须随预检 GET 发出去');
  });

  test('预检①：明显媒体直通 ⇒ 零网络', () async {
    var hits = 0;
    final server = await _spawn((req) async {
      hits++;
      await req.response.close();
    });
    addTearDown(server.close);

    final check = await precheckNonMedia(
      'http://127.0.0.1:${server.port}/hls/master.m3u8?sign=abc',
      const {},
    );
    expect(check.isKeep, isTrue);
    expect(hits, 0, reason: '明显媒体的 URL 不许发预检 GET');
  });

  test('预检用播放页地址补全根相对 HLS 路径', () async {
    final server = await _spawn((req) async {
      req.response.headers.contentType = ContentType.html;
      req.response.write('<video src="/hls/master.m3u8?variant=1"></video>');
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';

    final check = await precheckNonMedia('$base?episode=2', const {});

    expect(check.url, '$base/hls/master.m3u8?variant=1');
    expect(check.error, isNull);
  });

  test('预检用重定向后的播放页地址补全根相对 HLS 路径', () async {
    final pageServer = await _spawn((req) async {
      req.response.headers.contentType = ContentType.html;
      req.response.write('<video src="/hls/master.m3u8"></video>');
      await req.response.close();
    });
    addTearDown(() => pageServer.close(force: true));
    final pageBase = 'http://127.0.0.1:${pageServer.port}';
    final entryServer = await _spawn((req) async {
      await req.response.redirect(Uri.parse('$pageBase/watch.html'));
    });
    addTearDown(() => entryServer.close(force: true));

    final check = await precheckNonMedia(
      'http://127.0.0.1:${entryServer.port}/entry',
      const {},
    );

    expect(check.url, '$pageBase/hls/master.m3u8');
    expect(check.error, isNull);
  });

  test('预检③：纯 HTML 页 ⇒ fail，人话里点明是网页不是媒体流', () async {
    final server = await _spawn((req) async {
      req.response.headers.contentType = ContentType.html;
      req.response.write('<html><body>请下载客户端观看</body></html>');
      await req.response.close();
    });
    addTearDown(server.close);

    final check = await precheckNonMedia(
      'http://127.0.0.1:${server.port}/v_1wc7muawbrc.html',
      const {},
    );
    expect(check.url, isNull);
    expect(check.error, isNotNull);
    expect(check.error, contains('网页'));
  });

  test('预检自身失败（上游不响应/超时）⇒ keep，不拦播放（行为与修复前一致）', () async {
    final server = await _spawn((req) async {
      await Future<void>.delayed(const Duration(seconds: 2));
      await req.response.close();
    });
    addTearDown(server.close);

    final check = await precheckNonMedia(
      'http://127.0.0.1:${server.port}/api/?key=K&url=NBY-X',
      const {},
      timeout: const Duration(milliseconds: 200),
    );
    expect(check.isKeep, isTrue);
  });

  test('只把来源明确标记的 HTML 地址视为播放网页', () {
    const label = '优酷4K①（需 parse）';
    expect(isDeclaredPlaybackPage('https://source.test/v.html?x=1', label),
        isTrue);
    expect(isDeclaredPlaybackPage('https://source.test/v.html', '优酷4K①'),
        isFalse);
    expect(isDeclaredPlaybackPage('https://source.test/v.m3u8', label), isFalse);
    expect(isDeclaredPlaybackPage('https://source.test/play/1', label), isFalse);
  });

  test('明确标记的网页超时后提示换线路', () async {
    final server = await _spawn((req) async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    final check = await precheckNonMedia(
      'http://127.0.0.1:${server.port}/watch.html',
      const {},
      declaredPlaybackPage: true,
      timeout: const Duration(milliseconds: 50),
    );
    expect(check.error, contains('未解析出可播放的媒体流'));
    expect(check.error, contains('换一条线路'));
  });

  test('明确标记的网页可以换成内嵌媒体，或直接返回媒体', () async {
    final server = await _spawn((req) async {
      if (req.uri.path == '/direct.html') {
        req.response.headers.contentType = ContentType('video', 'mp4');
      } else {
        req.response.headers.contentType = ContentType.html;
        req.response.write('<video src="https://cdn.test/a.m3u8"></video>');
      }
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    final page = await precheckNonMedia('$base/watch.html', const {},
        declaredPlaybackPage: true);
    final media = await precheckNonMedia('$base/direct.html', const {},
        declaredPlaybackPage: true);

    expect(page.url, 'https://cdn.test/a.m3u8');
    expect(media.isKeep, isTrue);
  });

  test('证红开关语义：短路 ⇒ 一切原样放行（把预检短路掉时 ②③ 用例必红）', () async {
    final server = await _spawn((req) async {
      req.response.headers.contentType = ContentType.html;
      req.response.write('<html><body>请下载客户端观看</body></html>');
      await req.response.close();
    });
    addTearDown(server.close);

    debugShortCircuitNonMediaPrecheck = true;
    final check = await precheckNonMedia(
      'http://127.0.0.1:${server.port}/v_x.html',
      const {},
    );
    // 短路后这条候选原样放行 ⇒ 正是"预检被短路 ⇒ 应拦的没拦"的红形态
    expect(check.isKeep, isTrue);
  });

  test('playlistVerified 为真时跳过网络探测，避免非 .m3u8 后缀清单白等超时', () async {
    var hits = 0;
    final server = await _spawn((req) async {
      hits++;
      await Future<void>.delayed(const Duration(seconds: 2));
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    final check = await precheckNonMedia(
      'http://127.0.0.1:${server.port}/m.php?id=1',
      const {},
      playlistVerified: true,
      timeout: const Duration(milliseconds: 50),
    );
    expect(check.isKeep, isTrue);
    expect(hits, 0);
  });

  test('动态脚本路径返回 200 #EXTM3U 或媒体 MIME 后 5 分钟内重进零网络复用，过期后重新探测', () async {
    var now = DateTime.utc(2026, 12, 22, 10, 0, 0);
    nonMediaPrecheckClock = () => now;
    var hits = 0;
    final server = await _spawn((req) async {
      hits++;
      req.response.headers.contentType = ContentType.text;
      req.response.write('#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nseg0.ts\n');
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));
    final url = 'http://127.0.0.1:${server.port}/m.php?id=164329';

    final first = await precheckNonMedia(url, const {'Referer': 'https://ref.test/'});
    final second = await precheckNonMedia(url, const {'referer': 'https://ref.test/'});
    expect(first.isKeep, isTrue);
    expect(second.isKeep, isTrue);
    expect(hits, 1, reason: '同 URL 与同请求头在 TTL 内应直接复用已验证缓存');

    // 请求头变化必须重新探测，不串缓存
    final differentHeader =
        await precheckNonMedia(url, const {'Referer': 'https://other.test/'});
    expect(differentHeader.isKeep, isTrue);
    expect(hits, 2);

    // 超过 5 分钟 TTL 后失效并重新探测
    now = now.add(const Duration(minutes: 6));
    final expired = await precheckNonMedia(url, const {'Referer': 'https://ref.test/'});
    expect(expired.isKeep, isTrue);
    expect(hits, 3);
  });

  test('超时、非 2xx、纯 HTML 与 JSON 信封绝不写入已验证媒体缓存', () async {
    var hits = 0;
    final server = await _spawn((req) async {
      hits++;
      if (req.uri.path == '/timeout.php') {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await req.response.close();
        return;
      }
      if (req.uri.path == '/html.php') {
        req.response.headers.contentType = ContentType.html;
        req.response.write('<html><body>not a stream</body></html>');
        await req.response.close();
        return;
      }
      if (req.uri.path == '/err.php') {
        req.response.statusCode = HttpStatus.forbidden;
        req.response.headers.contentType = ContentType('video', 'mp4');
        await req.response.close();
        return;
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'code': 200, 'url': 'https://cdn.test/live.m3u8'}));
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';

    for (var i = 0; i < 2; i++) {
      final c = await precheckNonMedia(
        '$base/timeout.php',
        const {},
        timeout: const Duration(milliseconds: 50),
      );
      expect(c.isKeep, isTrue);
    }
    expect(hits, 2, reason: '超时放行绝不能写入缓存');

    for (var i = 0; i < 2; i++) {
      final c = await precheckNonMedia('$base/html.php', const {});
      expect(c.error, isNotNull);
    }
    expect(hits, 4, reason: 'HTML 失败结果绝不能写入缓存');

    for (var i = 0; i < 2; i++) {
      final c = await precheckNonMedia('$base/err.php', const {});
      expect(c.isKeep, isTrue);
    }
    expect(hits, 6, reason: '非 2xx 响应绝不能写入缓存');

    for (var i = 0; i < 2; i++) {
      final c = await precheckNonMedia('$base/envelope.php', const {});
      expect(c.url, 'https://cdn.test/live.m3u8');
    }
    expect(hits, 8, reason: 'JSON 信封替换地址不写入直通缓存');
  });

  test('rememberVerifiedMediaUrl 仅放行普通候选，不绕过 declaredPlaybackPage 守卫', () async {
    var hits = 0;
    final server = await _spawn((req) async {
      hits++;
      req.response.headers.contentType = ContentType.html;
      req.response.write('<html><body>watch page</body></html>');
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));
    final url = 'http://127.0.0.1:${server.port}/watch.html';

    rememberVerifiedMediaUrl(url, const {});
    final normal = await precheckNonMedia(url, const {});
    expect(normal.isKeep, isTrue);
    expect(hits, 0);

    final declared = await precheckNonMedia(
      url,
      const {},
      declaredPlaybackPage: true,
    );
    expect(declared.error, isNotNull);
    expect(hits, 1);
  });

  test('本机代理 /s/ 流在非声明播放页时直接放行，不阻塞预检', () async {
    var hits = 0;
    final server = await _spawn((req) async {
      hits++;
      await Future<void>.delayed(const Duration(seconds: 2));
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    final check = await precheckNonMedia(
      'http://127.0.0.1:${server.port}/s/token123/stream',
      const {},
      timeout: const Duration(milliseconds: 50),
    );
    expect(check.isKeep, isTrue);
    expect(hits, 0);
  });
}

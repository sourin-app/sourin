// ═══════════════════════════════════════════════════════════════════════
//  非媒体预检（T4-I，2026-10-31）—— mpv 起播前的最后一道关口
// ═══════════════════════════════════════════════════════════════════════
//
// 播放网页、分享页和 JSON 解析接口都可能返回 HTTP 200，但不能直接作为媒体解码。
// # 判据落在通用机制上（**不许特定域名硬编码加头/加判**）
//
// ```text
// ① 明显媒体（path 去参后以 .m3u8/.mpd/.mp4/… 结尾）⇒ 直通，零成本不碰网络；
// ② 看不出来的 ⇒ 带**候选自带头**限时 GET 一发：
//      JSON 且带 http(s) 的 `url` / `data.url` 字段（TVBox 解析接口的通用契约）
//        ⇒ 用它替换起播地址（apprj 的 parse_urls 实测就是这个形状）；
//      HTML ⇒ 刮 m3u8，刮得到 ⇒ 替换；刮不到 ⇒ 人话报错（不再"格式解不了"）；
//      视频/音频/二进制 ⇒ 原样起播（mpv 自己会解）。
//   只追一跳，不递归；网络失败/超时 ⇒ 原样起播（行为与修复前一致）。
// ③ 未解析的分享页不是可播放的直链。
// ```
//
// # HTTP 客户端为什么用 dart:io 的 [HttpClient]
//
// 与 lib/core/danmaku.dart 同一条纪律：pubspec.yaml 不在本批写范围内，
// lib 里也没有任何 `package:http` 的先例 —— 全仓 HTTP 都是 dart:io。

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// 预检应答体最多读多少字节（信封/页面都在这个量级；绝不吞视频流）
const int kPrecheckMaxBodyBytes = 64 * 1024;

/// 预检命中 4xx/5xx 文本错误页时最多读多少字节用于提炼具体原因
const int kPrecheckErrorBodyMaxBytes = 8 * 1024;

/// 预检结论
///
/// 三选一：[keep]（原样起播）/ [substitute]（换成直链起播）/ [fail]（人话报错）。
class NonMediaCheck {
  /// 非 null ⇒ 用这个地址起播（替换原候选地址）
  final String? url;

  /// 非 null ⇒ 不要起播，把这段人话给用户（与 [url] 互斥）
  final String? error;

  const NonMediaCheck.keep()
      : url = null,
        error = null;
  const NonMediaCheck.substitute(this.url) : error = null;
  const NonMediaCheck.fail(this.error)
      : url = null;

  bool get isKeep => url == null && error == null;
}

/// 携带结构化脱敏元数据的非媒体预检结果。
///
/// 在完全保留 [NonMediaCheck] 既有语义的前提下，为播放页提供可读的
/// [specificReason]、[httpStatus]、[contentType] 与纯公开域名 [host]。
class NonMediaPrecheckOutcome {
  const NonMediaPrecheckOutcome({
    required this.check,
    this.httpStatus,
    this.contentType,
    this.specificReason,
    this.host,
  });

  final NonMediaCheck check;
  final int? httpStatus;
  final String? contentType;
  final String? specificReason;
  final String? host;

  String? get url => check.url;
  String? get error => check.error;
  bool get isKeep => check.isKeep;
}

typedef NonMediaCheckDetail = NonMediaPrecheckOutcome;

const _pageWithoutStream = NonMediaCheck.fail(
  '这条线路返回的是播放网页，未解析出可播放的媒体流。请换一条线路。',
);

/// Require both the source's parse label and an explicit HTML path.
bool isDeclaredPlaybackPage(String url, String? label) {
  if (label == null ||
      !(label.contains('需 parse') || label.contains('需解析'))) {
    return false;
  }
  final uri = Uri.tryParse(url.trim());
  if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
    return false;
  }
  final path = uri.path.toLowerCase();
  return path.endsWith('.html') ||
      path.endsWith('.htm') ||
      path.endsWith('.shtml');
}

/// 测试注入点：true ⇒ 预检整体短路（一切候选原样放行）。
///
/// 门禁的「证红」开关：把它置真后，预检用例必须变红 ——
/// 证明用例真的踩在预检上，而不是恒真式。生产代码**永不**写它。
@visibleForTesting
bool debugShortCircuitNonMediaPrecheck = false;

/// URL 是不是**明显是媒体流**（去 query/fragment 后 path 的扩展名）
///
/// 宽进判据：只用来**跳过**预检（少一次 GET），不用来判"能播" ——
/// 判错的代价只是多一发限时 GET，不会错杀。
bool pathHasMediaExt(String url) {
  final path = url.split(RegExp('[?#]')).first.toLowerCase();
  const exts = [
    '.m3u8', '.mpd', '.mp4', '.mkv', '.flv',
    '.ts', '.webm', '.mov', '.m4a', '.aac', '.mp3',
  ];
  return exts.any(path.endsWith);
}

/// 解析接口信封里能当流地址的字段（TVBox 生态通用契约：顶层 `url`，或 `data.url`）
///
/// ```text
/// 实测（api.nbyjson.top:7788）：
///   {"code":200, "playVodId":76902, "ip":"…", "url":"http://…/getM3u8?…", …}
/// `url` 必须是 http(s) 才认 —— 塞 base64/空串的一律不认（不猜）。
/// ```
String? envelopeUrlOf(String body) {
  final Object? v;
  try {
    v = jsonDecode(body);
  } catch (_) {
    return null;
  }
  if (v is! Map) return null;
  String? fromMap(Object? node) {
    if (node is! Map) return null;
    final u = node['url'];
    if (u is! String) return null;
    final t = u.trim();
    return (t.startsWith('http://') || t.startsWith('https://')) ? t : null;
  }

  return fromMap(v) ?? fromMap(v['data']);
}

final RegExp _quotedM3u8 = RegExp('''["']([^"']*\\.m3u8[^"']*)["']''');

/// 从 HTML 里刮第一个 `.m3u8` 直链（引号里的字符串；相对地址用 [pageUrl] 补全）
///
/// 与 Rust 侧 `tvbox.rs::extract_m3u8` 同一条思路：页面正文里带引号的
/// `.m3u8` 串才是"页里藏着真流"的可靠形状（无引号裸串误报率高，不认）。
String? extractM3u8FromHtml(String body, {String? pageUrl}) {
  for (final m in _quotedM3u8.allMatches(body)) {
    var u = m.group(1)?.trim();
    if (u == null || u.isEmpty) continue;
    if (u.startsWith('//')) u = 'https:$u';
    if (u.startsWith('http://') || u.startsWith('https://')) return u;
    // 相对地址：`/hls/x.m3u8` ⇒ 接 pageUrl 的 scheme://host
    if (u.startsWith('/') && pageUrl != null) {
      final base = Uri.tryParse(pageUrl);
      if (base != null &&
          (base.scheme == 'http' || base.scheme == 'https') &&
          base.host.isNotEmpty) {
        return '${base.origin}$u';
      }
    }
  }
  return null;
}

bool _isExplicitErrorJsonEnvelope(String body) {
  final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } catch (_) {
    return false;
  }
  if (decoded is! Map) return false;
  bool hasNonEmptyText(Object? v) => v is String && v.trim().isNotEmpty;
  if (decoded['success'] == false || decoded['ok'] == false) return true;
  for (final k in const [
    'error',
    'err',
    'msg',
    'message',
    'error_msg',
    'errmsg',
  ]) {
    if (hasNonEmptyText(decoded[k])) return true;
  }
  final code = decoded['code'] ?? decoded['status'];
  if (code is num && code >= 400) return true;
  if (code is String) {
    final parsed = int.tryParse(code.trim());
    if (parsed != null && parsed >= 400) return true;
  }
  if (decoded.containsKey('url')) return true;
  final data = decoded['data'];
  if (data is Map && data.containsKey('url')) return true;
  return false;
}

bool _isNonMediaTextMime(String ctMain) {
  if (!ctMain.startsWith('text/')) return false;
  if (ctMain.contains('html') || ctMain.contains('mpegurl')) return false;
  return true;
}

/// 预检判据（**纯函数**，门禁直接喂应答读数，不碰网络）
///
/// [status] / [contentType] / [body] 是一次 GET 的读数；
/// [body] 仅当 Content-Type 是 json/html/text 时有值（截前 64KB），
/// 视频/二进制应答恒为 null。
/// [pageUrl] 是最终响应页的地址，用来补全 HTML 里的根相对 HLS 地址。
NonMediaCheck decideFromFetch({
  required int status,
  required String contentType,
  String? body,
  String? pageUrl,
}) {
  final ctMain = contentType.split(';').first.trim().toLowerCase();
  if (status >= 400) {
    if (_isStrictMediaMime(ctMain)) {
      return const NonMediaCheck.keep();
    }
    return NonMediaCheck.fail(
      '线路请求失败（HTTP $status），未返回可播放的媒体流。请换一条线路。',
    );
  }
  if (status == 200 && ctMain.contains('json')) {
    final u = body == null ? null : envelopeUrlOf(body);
    if (u != null) return NonMediaCheck.substitute(u);
    if (body != null && _isExplicitErrorJsonEnvelope(body)) {
      return const NonMediaCheck.fail(
        '解析接口返回了错误响应，未提供可播放的媒体流。请换一条线路。',
      );
    }
    return const NonMediaCheck.keep(); // 是 JSON 但不是信封 ⇒ 不猜，mpv 直连（行为同旧）
  }
  if (ctMain.contains('html')) {
    final u = body == null ? null : extractM3u8FromHtml(body, pageUrl: pageUrl);
    if (u != null) return NonMediaCheck.substitute(u);
    // 网页/分享页：不把它塞给 mpv 假装是流（mpv 只会说"格式解不了"）
    return _pageWithoutStream;
  }
  if (_isNonMediaTextMime(ctMain) && body != null) {
    final trimmed = body.replaceFirst(RegExp(r'^\uFEFF'), '').trimLeft();
    if (trimmed.startsWith('#EXTM3U')) {
      return const NonMediaCheck.keep();
    }
    final u = extractM3u8FromHtml(body, pageUrl: pageUrl);
    if (u != null) return NonMediaCheck.substitute(u);
    return const NonMediaCheck.fail(
      '这条线路返回的是纯文本内容，未解析出可播放的媒体流。请换一条线路。',
    );
  }
  return const NonMediaCheck.keep(); // 视频/音频/二进制 ⇒ 原样（mpv 自己会解）
}

final RegExp _precheckAllowedHostChars = RegExp(r'^[a-z0-9.-]+$');
final RegExp _precheckIpv4Host = RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}$');
final RegExp _precheckAllDigits = RegExp(r'^\d+$');
final RegExp _precheckScriptStyleBlock = RegExp(
  r'<(?:script|style|noscript)[^>]*>[\s\S]*?</(?:script|style|noscript)>',
  caseSensitive: false,
);
final RegExp _precheckHtmlTitle = RegExp(
  r'<title[^>]*>([\s\S]*?)</title>',
  caseSensitive: false,
);
final RegExp _precheckHtmlTags = RegExp(r'<[^>]+>');
final RegExp _precheckUrlPattern = RegExp(
  r'''(?:https?|rtmps?|rtsps?)://[^\s<>"']+''',
  caseSensitive: false,
);
final RegExp _precheckIpv4Text = RegExp(
  r'\b(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?\b',
);
final RegExp _precheckIpv6Text = RegExp(
  r'\[?[0-9a-fA-F]{0,4}:[0-9a-fA-F:]{2,}\]?(?::\d{1,5})?',
);
final RegExp _precheckCredentialHeader = RegExp(
  r'\b(?:authorization|proxy-authorization|cookie|set-cookie)\s*:\s*[^\r\n;,]+',
  caseSensitive: false,
);
final RegExp _precheckCredentialAssign = RegExp(
  r'''(\b(?:access[_-]?token|refresh[_-]?token|token|api[_-]?key|apikey|secret|password|passwd|pwd|authorization|auth|signature|sign|cookie)\b["']?\s*[:=]\s*)(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\s&,;\r\n]+)''',
  caseSensitive: false,
);
final RegExp _precheckBearerToken = RegExp(
  r'\b(Bearer|Basic)\s+[A-Za-z0-9\-._~+/=]{6,}',
  caseSensitive: false,
);

String? _sanitizePublicHostFromUrl(String? rawUrl) {
  if (rawUrl == null || rawUrl.trim().isEmpty) return null;
  final uri = Uri.tryParse(rawUrl.trim());
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return null;
  }
  final host = uri.host.trim().toLowerCase();
  if (host.isEmpty || host.length > 253) return null;
  if (!_precheckAllowedHostChars.hasMatch(host)) return null;
  if (!host.contains('.') ||
      host.startsWith('.') ||
      host.endsWith('.') ||
      host.contains('..')) {
    return null;
  }
  if (host == 'localhost' ||
      host.endsWith('.localhost') ||
      host.endsWith('.local') ||
      host.endsWith('.internal') ||
      host.endsWith('.lan') ||
      host.endsWith('.home.arpa')) {
    return null;
  }
  if (_precheckIpv4Host.hasMatch(host)) return null;
  final labels = host.split('.');
  if (labels.length < 2) return null;
  for (final label in labels) {
    if (label.isEmpty ||
        label.length > 63 ||
        label.startsWith('-') ||
        label.endsWith('-')) {
      return null;
    }
  }
  if (_precheckAllDigits.hasMatch(labels.last)) return null;
  return host;
}

String _sanitizePrecheckText(String? raw, {int maxChars = 120}) {
  if (raw == null || raw.isEmpty) return '';
  var text = raw.replaceAll(_precheckScriptStyleBlock, ' ');
  text = text.replaceAll(_precheckHtmlTags, ' ');
  text = text.replaceAll('&nbsp;', ' ');
  text = text.replaceAll('&amp;', '&');
  text = text.replaceAll('&lt;', '<');
  text = text.replaceAll('&gt;', '>');
  text = text.replaceAll('&quot;', '"');
  text = text.replaceAll(_precheckUrlPattern, '（地址已隐藏）');
  text = text.replaceAll(_precheckCredentialHeader, '（凭据已隐藏）');
  text = text.replaceAllMapped(
    _precheckBearerToken,
    (m) => '${m[1]} （凭据已隐藏）',
  );
  text = text.replaceAllMapped(
    _precheckCredentialAssign,
    (m) => '${m[1]}（凭据已隐藏）',
  );
  text = text.replaceAll(_precheckIpv4Text, '（网络地址已隐藏）');
  text = text.replaceAllMapped(_precheckIpv6Text, (m) {
    final hit = m[0] ?? '';
    if (hit.contains('::') || ':'.allMatches(hit).length >= 3) {
      return '（网络地址已隐藏）';
    }
    return hit;
  });
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (text.isEmpty) return '';
  if (maxChars > 0 && text.runes.length > maxChars) {
    final cut = String.fromCharCodes(text.runes.take(maxChars - 1)).trimRight();
    return '$cut…';
  }
  return text;
}

String? _extractJsonErrorSummary(String body) {
  final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;

  String? pickMessage(Map<dynamic, dynamic> map) {
    for (final key in const [
      'msg',
      'message',
      'error_msg',
      'errmsg',
      'error',
      'err',
      'reason',
      'detail',
    ]) {
      final val = map[key];
      if (val is String && val.trim().isNotEmpty) {
        final cleaned = _sanitizePrecheckText(val, maxChars: 96);
        if (cleaned.isNotEmpty) return cleaned;
      }
    }
    return null;
  }

  String? pickCode(Map<dynamic, dynamic> map) {
    final rawCode = map['code'] ?? map['status'];
    if (rawCode is num && rawCode != 0 && rawCode != 200) {
      return rawCode.toInt().toString();
    }
    if (rawCode is String) {
      final t = rawCode.trim();
      if (t.isNotEmpty && t != '0' && t != '200' && t.length <= 24) {
        return _sanitizePrecheckText(t, maxChars: 24);
      }
    }
    return null;
  }

  final nested = decoded['data'] is Map ? decoded['data'] as Map : null;
  final msg = pickMessage(decoded) ?? (nested != null ? pickMessage(nested) : null);
  final code = pickCode(decoded) ?? (nested != null ? pickCode(nested) : null);
  if (msg != null && code != null && !msg.contains(code)) {
    return '错误码 $code：$msg';
  }
  if (msg != null) return msg;
  if (code != null) return '错误码 $code';
  return null;
}

String? _extractHtmlSummary(String body) {
  final titleMatch = _precheckHtmlTitle.firstMatch(body);
  if (titleMatch != null) {
    final title = _sanitizePrecheckText(titleMatch.group(1), maxChars: 80);
    if (title.isNotEmpty) return title;
  }
  final snippet = _sanitizePrecheckText(body, maxChars: 80);
  if (snippet.isNotEmpty) return snippet;
  return null;
}

/// 纯函数：在保留 [decideFromFetch] 完全一致结论的前提下，额外提取脱敏的具体原因、
/// HTTP 状态码、MIME 类型与纯公开域名。
NonMediaPrecheckOutcome decideDetailFromFetch({
  required int status,
  required String contentType,
  String? body,
  String? pageUrl,
}) {
  final check = decideFromFetch(
    status: status,
    contentType: contentType,
    body: body,
    pageUrl: pageUrl,
  );
  final ctMain = contentType.split(';').first.trim().toLowerCase();
  final host = _sanitizePublicHostFromUrl(pageUrl);
  if (check.error == null) {
    return NonMediaPrecheckOutcome(
      check: check,
      httpStatus: status,
      contentType: ctMain.isEmpty ? null : ctMain,
      host: host,
    );
  }

  String? specificReason;
  if (status >= 400) {
    String? detailSnippet;
    if (body != null && body.trim().isNotEmpty) {
      if (ctMain.contains('json') || body.trimLeft().startsWith('{')) {
        detailSnippet = _extractJsonErrorSummary(body);
      }
      detailSnippet ??= ctMain.contains('html')
          ? _extractHtmlSummary(body)
          : _sanitizePrecheckText(body, maxChars: 80);
      if (detailSnippet != null && detailSnippet.isEmpty) detailSnippet = null;
    }
    if (detailSnippet != null) {
      specificReason = '预检请求返回 HTTP $status：$detailSnippet';
    } else if (ctMain.isNotEmpty) {
      specificReason = '预检请求返回 HTTP $status（内容类型 $ctMain）';
    } else {
      specificReason = '预检请求返回 HTTP $status，未提供有效媒体流';
    }
  } else if (status == 200 && ctMain.contains('json')) {
    final jsonSummary = body == null ? null : _extractJsonErrorSummary(body);
    specificReason = jsonSummary != null
        ? '解析接口返回 JSON 错误：$jsonSummary'
        : '解析接口返回的 JSON 未包含可播放媒体地址';
  } else if (ctMain.contains('html')) {
    final htmlSummary = body == null ? null : _extractHtmlSummary(body);
    specificReason = htmlSummary != null
        ? '返回 HTML 网页（$htmlSummary），未提取到可播放媒体流'
        : '返回 HTML 播放网页，未提取到可播放媒体流';
  } else if (_isNonMediaTextMime(ctMain)) {
    final textSnippet = _sanitizePrecheckText(body, maxChars: 80);
    specificReason = textSnippet.isNotEmpty
        ? '返回非媒体纯文本（$ctMain）：$textSnippet'
        : '返回非媒体纯文本内容（$ctMain）';
  } else {
    specificReason = _sanitizePrecheckText(check.error, maxChars: 120);
  }

  return NonMediaPrecheckOutcome(
    check: check,
    httpStatus: status,
    contentType: ctMain.isEmpty ? null : ctMain,
    specificReason: specificReason.isEmpty ? null : specificReason,
    host: host,
  );
}

Future<String> _readLimitedTextBody(
  HttpClientResponse resp, {
  required int maxBytes,
  required Duration timeout,
}) async {
  final sb = StringBuffer();
  var total = 0;
  final done = Completer<void>();
  late StreamSubscription<List<int>> sub;
  sub = resp.listen(
    (chunk) {
      sb.write(utf8.decode(chunk, allowMalformed: true));
      total += chunk.length;
      if (total >= maxBytes && !done.isCompleted) {
        unawaited(sub.cancel());
        done.complete();
      }
    },
    onDone: done.complete,
    onError: (Object e) {
      if (!done.isCompleted) done.completeError(e);
    },
  );
  await done.future.timeout(timeout);
  return sb.toString();
}

/// 携带脱敏具体原因与结构化字段的非媒体预检入口（供播放页展示与反馈摘要使用）。
///
/// 相比 [precheckNonMedia]：
/// - 保留全部直通、缓存与替换判定；
/// - 当响应为 `status >= 400` 的文本/JSON/HTML 错误页时，限流读取最多 8KB 正文以提取可读错误摘要。
Future<NonMediaPrecheckOutcome> precheckNonMediaDetailed(
  String url,
  Map<String, String> headers, {
  HttpClient? client,
  Duration timeout = const Duration(seconds: 3),
  bool declaredPlaybackPage = false,
  bool playlistVerified = false,
}) async {
  if (debugShortCircuitNonMediaPrecheck || playlistVerified) {
    return const NonMediaPrecheckOutcome(check: NonMediaCheck.keep());
  }
  final u = url.trim();
  if (!(u.startsWith('http://') || u.startsWith('https://'))) {
    return const NonMediaPrecheckOutcome(check: NonMediaCheck.keep());
  }
  if (pathHasMediaExt(u)) {
    return const NonMediaPrecheckOutcome(check: NonMediaCheck.keep());
  }
  final parsedUri = Uri.tryParse(u);
  if (!declaredPlaybackPage &&
      parsedUri != null &&
      (parsedUri.host == '127.0.0.1' || parsedUri.host == 'localhost') &&
      parsedUri.path.startsWith('/s/')) {
    return const NonMediaPrecheckOutcome(check: NonMediaCheck.keep());
  }
  final cacheKey = _verifiedMediaCacheKey(u, headers);
  final cached = _verifiedMediaCache[cacheKey];
  if (cached != null) {
    final age = nonMediaPrecheckClock().difference(cached.verifiedAt);
    if (age.isNegative || age >= kPrecheckVerifiedCacheTtl) {
      _verifiedMediaCache.remove(cacheKey);
    } else if (!declaredPlaybackPage || cached.strictMediaMime) {
      _verifiedMediaCache.remove(cacheKey);
      _verifiedMediaCache[cacheKey] = cached;
      return const NonMediaPrecheckOutcome(check: NonMediaCheck.keep());
    }
  }

  HttpClient? own;
  final io = client ??
      (own = HttpClient()
        ..connectionTimeout = const Duration(seconds: 3)
        ..findProxy = (_) => 'DIRECT');
  try {
    final requestUri = Uri.parse(u);
    final req = await io.getUrl(requestUri).timeout(timeout);
    headers.forEach(req.headers.set);
    final resp = await req.close().timeout(timeout);

    final ct =
        (resp.headers.value(HttpHeaders.contentTypeHeader) ?? '').toLowerCase();
    final ctMain = ct.split(';').first.trim();
    final isTextLike =
        ctMain.contains('json') || ctMain.contains('html') || ctMain.contains('text');
    final tooBig = resp.contentLength > kPrecheckMaxBodyBytes * 16;
    String? body;
    if (resp.statusCode < 400 && isTextLike && !tooBig) {
      body = await _readLimitedTextBody(
        resp,
        maxBytes: kPrecheckMaxBodyBytes,
        timeout: timeout,
      );
    } else if (resp.statusCode >= 400 && isTextLike && !tooBig) {
      body = await _readLimitedTextBody(
        resp,
        maxBytes: kPrecheckErrorBodyMaxBytes,
        timeout: timeout,
      );
    } else {
      try {
        await resp.listen((_) {}).cancel().timeout(timeout);
      } catch (_) {}
    }
    var pageUri = requestUri;
    for (final redirect in resp.redirects) {
      pageUri = pageUri.resolveUri(redirect.location);
    }
    final outcome = decideDetailFromFetch(
      status: resp.statusCode,
      contentType: ct,
      body: body,
      pageUrl: pageUri.toString(),
    );
    final is2xx = resp.statusCode >= 200 && resp.statusCode < 300;
    final strictMedia = is2xx && _isStrictMediaMime(ctMain);
    if (declaredPlaybackPage && outcome.isKeep) {
      if (!strictMedia) {
        return NonMediaPrecheckOutcome(
          check: _pageWithoutStream,
          httpStatus: resp.statusCode,
          contentType: ctMain.isEmpty ? null : ctMain,
          specificReason: '该线路标记为播放网页，且响应未提供可播放媒体流',
          host: _sanitizePublicHostFromUrl(pageUri.toString()),
        );
      }
    }
    if (is2xx && outcome.isKeep && _isConfirmedMediaResponse(ctMain, body)) {
      rememberVerifiedMediaUrl(u, headers, strictMediaMime: strictMedia);
    }
    return outcome;
  } catch (_) {
    if (declaredPlaybackPage) {
      return NonMediaPrecheckOutcome(
        check: _pageWithoutStream,
        specificReason: '该线路标记为播放网页，预检未能获取到可播放媒体流',
        host: _sanitizePublicHostFromUrl(u),
      );
    }
    return const NonMediaPrecheckOutcome(check: NonMediaCheck.keep());
  } finally {
    own?.close(force: true);
  }
}

/// 已验证为可播放媒体流的短时内存缓存有效期（仅存 2xx 实证媒体 / `#EXTM3U` 或已出首帧的直通地址）
const Duration kPrecheckVerifiedCacheTtl = Duration(minutes: 5);

/// 已验证媒体地址内存缓存上限（LRU 淘汰，避免长期驻留）
const int kPrecheckVerifiedCacheMaxEntries = 128;

class _VerifiedMediaEntry {
  final DateTime verifiedAt;
  final bool strictMediaMime;

  const _VerifiedMediaEntry({
    required this.verifiedAt,
    required this.strictMediaMime,
  });
}

final LinkedHashMap<String, _VerifiedMediaEntry> _verifiedMediaCache =
    LinkedHashMap<String, _VerifiedMediaEntry>();

/// 测试时钟注入点，默认使用系统当前时间。
@visibleForTesting
DateTime Function() nonMediaPrecheckClock = DateTime.now;

/// 清空已验证媒体预检缓存（测试隔离用）。
@visibleForTesting
void clearNonMediaPrecheckCache() {
  _verifiedMediaCache.clear();
}

String _verifiedMediaCacheKey(String url, Map<String, String> headers) {
  if (headers.isEmpty) return url;
  final normalized = headers.entries
      .map((e) => MapEntry(e.key.trim().toLowerCase(), e.value.trim()))
      .toList()
    ..sort((a, b) {
      final k = a.key.compareTo(b.key);
      return k != 0 ? k : a.value.compareTo(b.value);
    });
  return jsonEncode(<Object>[
    url,
    [
      for (final e in normalized) [e.key, e.value],
    ],
  ]);
}

bool _isStrictMediaMime(String ctMain) {
  return ctMain.startsWith('video/') ||
      ctMain.startsWith('audio/') ||
      ctMain == 'application/octet-stream' ||
      ctMain == 'binary/octet-stream' ||
      ctMain == 'application/dash+xml' ||
      ctMain.contains('mpegurl');
}

bool _isConfirmedMediaResponse(String ctMain, String? body) {
  if (_isStrictMediaMime(ctMain)) return true;
  if (body != null) {
    final trimmed = body.replaceFirst(RegExp(r'^\uFEFF'), '').trimLeft();
    if (trimmed.startsWith('#EXTM3U')) return true;
  }
  return false;
}

/// 记住一条已经实证可直接播放的媒体地址（5 分钟 TTL、128 条 LRU 上限）。
///
/// 仅用于未经信封/HTML 替换、已证实可直接播放的 URL（2xx 实证媒体响应或播放器已出首帧），
/// 避免动态脚本后缀（如 `.php`）的 HLS 清单在短时间内返回重进时重复直连预检阻塞。
void rememberVerifiedMediaUrl(
  String url,
  Map<String, String> headers, {
  bool strictMediaMime = false,
}) {
  final u = url.trim();
  if (!(u.startsWith('http://') || u.startsWith('https://'))) return;
  if (pathHasMediaExt(u)) return;
  final key = _verifiedMediaCacheKey(u, headers);
  final prev = _verifiedMediaCache.remove(key);
  _verifiedMediaCache[key] = _VerifiedMediaEntry(
    verifiedAt: nonMediaPrecheckClock(),
    strictMediaMime: strictMediaMime || (prev?.strictMediaMime ?? false),
  );
  while (_verifiedMediaCache.length > kPrecheckVerifiedCacheMaxEntries) {
    _verifiedMediaCache.remove(_verifiedMediaCache.keys.first);
  }
}

/// 对一条候选流跑非媒体预检（`_startPlayback` 在 `_player.open` 之前调用）
///
/// # 行为契约
/// ```text
/// · 明显媒体（pathHasMediaExt）⇒ 直接 keep，不发网络；
/// · 短时已验证媒体缓存命中（5 分钟内实证 2xx 媒体 / #EXTM3U / 已出首帧）⇒ 直接 keep，不发网络；
/// · 非 http(s)（file:// 等）⇒ keep，本层不管本地形态；
/// · 需要取数时带 [headers]（候选自带头）限时 GET 一发，只读文本类前 64KB；
/// · 网络/超时失败 ⇒ 普通候选继续起播（不写入缓存），明确标记的播放网页提示换线路；
/// · [debugShortCircuitNonMediaPrecheck] 为真 ⇒ 整体短路（证红注入点）。
/// ```
Future<NonMediaCheck> precheckNonMedia(
  String url,
  Map<String, String> headers, {
  HttpClient? client,
  Duration timeout = const Duration(seconds: 3),
  bool declaredPlaybackPage = false,
  bool playlistVerified = false,
}) async {
  if (debugShortCircuitNonMediaPrecheck || playlistVerified) {
    return const NonMediaCheck.keep();
  }
  final u = url.trim();
  if (!(u.startsWith('http://') || u.startsWith('https://'))) {
    return const NonMediaCheck.keep();
  }
  if (pathHasMediaExt(u)) {
    return const NonMediaCheck.keep();
  }
  final parsedUri = Uri.tryParse(u);
  if (!declaredPlaybackPage &&
      parsedUri != null &&
      (parsedUri.host == '127.0.0.1' || parsedUri.host == 'localhost') &&
      parsedUri.path.startsWith('/s/')) {
    return const NonMediaCheck.keep();
  }
  final cacheKey = _verifiedMediaCacheKey(u, headers);
  final cached = _verifiedMediaCache[cacheKey];
  if (cached != null) {
    final age = nonMediaPrecheckClock().difference(cached.verifiedAt);
    if (age.isNegative || age >= kPrecheckVerifiedCacheTtl) {
      _verifiedMediaCache.remove(cacheKey);
    } else if (!declaredPlaybackPage || cached.strictMediaMime) {
      _verifiedMediaCache.remove(cacheKey);
      _verifiedMediaCache[cacheKey] = cached;
      return const NonMediaCheck.keep();
    }
  }

  HttpClient? own;
  final io = client ??
      (own = HttpClient()
        ..connectionTimeout = const Duration(seconds: 3)
        // 与全仓纪律同源：不读环境代理（代理会把「上游可读」测成「全失败」）
        ..findProxy = (_) => 'DIRECT');
  try {
    final requestUri = Uri.parse(u);
    final req = await io.getUrl(requestUri).timeout(timeout);
    headers.forEach(req.headers.set);
    final resp = await req.close().timeout(timeout);

    final ct =
        (resp.headers.value(HttpHeaders.contentTypeHeader) ?? '').toLowerCase();
    final ctMain = ct.split(';').first.trim();
    final isTextLike =
        ctMain.contains('json') || ctMain.contains('html') || ctMain.contains('text');
    // 内容长度守卫：>1MiB 的"文本"不该出现在解析信封/页面上 ⇒ 当二进制不读
    final tooBig = resp.contentLength > kPrecheckMaxBodyBytes * 16;
    String? body;
    if (resp.statusCode < 400 && isTextLike && !tooBig) {
      final sb = StringBuffer();
      var total = 0;
      final done = Completer<void>();
      late StreamSubscription<List<int>> sub;
      sub = resp.listen(
        (chunk) {
          sb.write(utf8.decode(chunk, allowMalformed: true));
          total += chunk.length;
          if (total >= kPrecheckMaxBodyBytes && !done.isCompleted) {
            unawaited(sub.cancel());
            done.complete();
          }
        },
        onDone: done.complete,
        onError: (Object e) {
          if (!done.isCompleted) done.completeError(e);
        },
      );
      await done.future.timeout(timeout);
      body = sb.toString();
    } else {
      // 视频/二进制：只看头，掐断连接（绝不吞视频流）
      try {
        await resp.listen((_) {}).cancel().timeout(timeout);
      } catch (_) {}
    }
    var pageUri = requestUri;
    for (final redirect in resp.redirects) {
      pageUri = pageUri.resolveUri(redirect.location);
    }
    final result = decideFromFetch(
      status: resp.statusCode,
      contentType: ct,
      body: body,
      pageUrl: pageUri.toString(),
    );
    final is2xx = resp.statusCode >= 200 && resp.statusCode < 300;
    final strictMedia = is2xx && _isStrictMediaMime(ctMain);
    if (declaredPlaybackPage && result.isKeep) {
      if (!strictMedia) return _pageWithoutStream;
    }
    if (is2xx && result.isKeep && _isConfirmedMediaResponse(ctMain, body)) {
      rememberVerifiedMediaUrl(u, headers, strictMediaMime: strictMedia);
    }
    return result;
  } catch (_) {
    return declaredPlaybackPage ? _pageWithoutStream : const NonMediaCheck.keep();
  } finally {
    own?.close(force: true);
  }
}

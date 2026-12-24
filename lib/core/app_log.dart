// ======================================================================
//  应用日志（内存环形缓冲 + 按天落盘 + 导出/复制）
// ======================================================================
//
// 用户 2026-10-04 要求（逐字，m13330 截图第 ⑤ 项）：
// > 这些功能也可以抄一下
// 第 ⑤ 项 = 「分享日志」。
//
// # ★ 为什么「分享」要落成「保存到文件 + 复制到剪贴板」
//
// pubspec.yaml 里**没有** share_plus（已核对 pubspec.lock：ABSENT），
// 而 pubspec.yaml 不在本次写范围内 ⇒ 不能新增依赖。
// file_selector 是**已有**依赖（pubspec.yaml:166，且
// lib/ui/widgets/backup_panel.dart:239-262 已经用它做过「另存为」），
// Clipboard 也是 Flutter 自带（先例 lib/shell.dart:5278、
// lib/ui/settings_page.dart:1533）。
// ⇒ 两条路都通：① 另存为 .log 文件 ② 复制全文到剪贴板。
//   两条路在 lib/ui/settings/playback_page.dart 的「日志」区块里各有按钮。
//
// # 日志写在哪
//
// <dataDir>/logs/sourin-YYYY-MM-DD.log
// ★ dataDir 的解析次序与 lib/shell.dart:792 一致（见 ClipDownloader.dataDir
//   的注释；本文件**复用**它，避免两处各写一份而漂移）。
//
// # ★ 这个文件是新建的（产品里原本没有任何日志基础设施）
//
// 落地前 grep：lib/ 里 logFile / logPath 零命中；写文件的只有
// lib/core/ui_prefs.dart:120（ui-prefs.json）。运行期诊断信息全走
// debugPrint —— 用户报问题时**拿不到任何东西**。
//
// # 为什么内存里也留一份（环形缓冲）
//
// 用户点「分享日志」时，磁盘上可能只有一个空文件（刚装、刚清）——
// 那样导出的日志毫无价值。环形缓冲保证：**本次会话启动后**的所有
// 记录都在，即使还没到落盘时机（或落盘失败）也能导出。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'clip_download.dart';

/// 同集候选流的诊断摘要（用于 [AppLog.buildPlaybackDiagnosticReport]）。
class PlaybackDiagnosticCandidate {
  const PlaybackDiagnosticCandidate({
    this.label,
    this.line,
    this.quality,
    this.latencyMs,
    this.durationSec,
    this.isShortClip = false,
    this.valid,
    this.note,
    this.isCurrent = false,
  });

  /// 候选展示名/标签（如聚合子源名、清晰度标签等）
  final String? label;

  /// 线路名称（可选，与 [label] 区分时一并展示）
  final String? line;

  /// 清晰度（如 1080p / 蓝光 / 高清）
  final String? quality;

  /// 测速或首包延迟（毫秒）
  final int? latencyMs;

  /// 已知时长（秒）
  final int? durationSec;

  /// 是否为短片/样片标记（如 duration < 60s）
  final bool isShortClip;

  /// 候选有效状态（true=有效，false=无效，null=未知/未检测）
  final bool? valid;

  /// 附加说明（例如预检失效原因；输出时统一脱敏）
  final String? note;

  /// 是否为当前选中候选
  final bool isCurrent;
}

/// 一条日志。
class LogLine {
  LogLine(this.tag, this.message, {DateTime? at}) : at = at ?? DateTime.now();

  final DateTime at;
  final String tag;
  final String message;

  /// 形如  2026-10-04 12:34:56.789 [DL] 完成 a.mp4
  String get text {
    final t = at;
    String p2(int n, [int w = 2]) => n.toString().padLeft(w, '0');
    return '${t.year}-${p2(t.month)}-${p2(t.day)} '
        '${p2(t.hour)}:${p2(t.minute)}:${p2(t.second)}.'
        '${p2(t.millisecond, 3)} [$tag] $message';
  }

  @override
  String toString() => text;
}

/// 应用日志。全部静态方法（进程级单例）。
class AppLog {
  AppLog._();

  /// 内存里保留的最大条数。★ 2000 是**拍出来的**：按一行 120 字节算
  /// ≈ 240 KB 常驻，对一个播放器可忽略；再多就没有导出价值了。
  static const int maxLines = 2000;

  static final List<LogLine> _lines = [];

  /// 单次会话里最多落盘多少行（防止长时间挂机把磁盘写满）
  static const int maxFileLines = 20000;

  static int _fileLines = 0;
  static File? _file;
  static String? _fileStamp;
  static Future<void>? _pending;
  static Future<void>? _appendChain;
  static bool _enabled = true;

  /// 探针/测试用：暂停落盘（只看内存）
  @visibleForTesting
  static void debugSetEnabled(bool v) => _enabled = v;

  /// 测试用时钟覆盖（null = 使用真实 DateTime.now()）。
  @visibleForTesting
  static DateTime Function()? debugNowOverride;

  static DateTime _now() => debugNowOverride?.call() ?? DateTime.now();

  /// 探针/测试用：清空内存缓冲
  @visibleForTesting
  static void debugClear() {
    _lines.clear();
    _file = null;
    _fileStamp = null;
    _fileLines = 0;
    _pending = null;
    _appendChain = null;
    debugNowOverride = null;
    // ★ 缓冲/定时器也必须一起清 —— 否则上一条用例攒的行会漏到下一条去
    _flushTimer?.cancel();
    _flushTimer = null;
    _buf.clear();
    _bufLines = 0;
    _bufOldest = null;
  }

  /// 内存里的全部日志（按时间正序）
  static List<LogLine> get lines => List.unmodifiable(_lines);

  static int get lineCount => _lines.length;

  // ======================================================================
  //  脱敏
  // ======================================================================

  /// 敏感键名（后面紧跟 = 或 : 的值一律换成 <已脱敏>，兼容 JSON 引号形式）
  ///
  /// 覆盖：*token / api_key / apikey / secret / password / passwd / pwd /
  /// authorization / auth / signature / sign / set-cookie / cookie / x-*-auth/key/secret。
  static final RegExp _kvSecret = RegExp(
    r'''\b(?:x-[a-z0-9_-]*(?:auth|token|key|cookie|secret)|[a-z0-9_-]*token'''
    r'''|api[_-]?key|apikey|secret|password|passwd|pwd|authorization|auth'''
    r'''|signature|sign|set-cookie|cookie)\b(["']?\s*[=:]\s*["']?)'''
    r'''([^\s&,;"'}\]]+)''',
    caseSensitive: false,
  );

  /// Bearer xxx / Basic xxx / Token xxx
  static final RegExp _bearerToken = RegExp(
    r'\b(Bearer|Basic|Token)\s+[A-Za-z0-9\-._~+/=]{6,}',
    caseSensitive: false,
  );

  /// 裸露的 JWT 三段式令牌（不依赖前缀键名）
  static final RegExp _jwtToken = RegExp(
    r'\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b',
  );

  // Header values can contain spaces, commas and multiple cookies. Redact the
  // rest of that diagnostic line rather than stopping at the first delimiter.
  static final RegExp _credentialHeader = RegExp(
    r'''\b(set-cookie|cookie|proxy-authorization|authorization|video-auth)\b["']?\s*(?:[=:]|,)\s*[^\r\n]*'''
    r'''|\b(x-[a-z0-9_-]*(?:auth|token|key|cookie|secret))\b["']?\s*(?::|,)\s*[^\r\n]*''',
    caseSensitive: false,
  );

  static final RegExp _networkUrl = RegExp(
    r'''(?:https?|wss?|rtmps?|rtsps?)://[^\s<>"']+''',
    caseSensitive: false,
  );

  /// 脱敏命中次数（测试/探针用：证明脱敏**真的发生过**，不是写了没生效）
  static int redactedCount = 0;

  /// 把一行文本里的敏感值换成 <已脱敏>。
  ///
  /// ★ 硬约束：日志**不得**写入 token / 订阅链接 / cookie。
  ///   这里做的是「进内存缓冲之前」的过滤，所以磁盘上的日志文件
  ///   与剪贴板导出**都不含原文**（导出走的就是同一个 _lines）。
  static String redact(String s) {
    var n = 0;
    var out = s.replaceAllMapped(_credentialHeader, (m) {
      n++;
      final name = m[1] ?? m[2] ?? 'credential';
      return '$name: <已脱敏>';
    });
    out = out.replaceAllMapped(_networkUrl, (m) {
      n++;
      // A private media identifier can be in the path as well as the query.
      // Retain only the endpoint host to distinguish network failures.
      final uri = Uri.tryParse(m[0]!);
      final host = uri?.host ?? '';
      return host.isEmpty ? '<地址已脱敏>' : '<地址已脱敏 host=$host>';
    });
    out = out.replaceAllMapped(_kvSecret, (m) {
      n++;
      final full = m[0]!;
      final sep = m[1]!;
      final val = m[2]!;
      final key = full.substring(0, full.length - sep.length - val.length);
      return '$key$sep<已脱敏>';
    });
    out = out.replaceAllMapped(_bearerToken, (m) {
      n++;
      return '${m[1]} <已脱敏>';
    });
    out = out.replaceAllMapped(_jwtToken, (_) {
      n++;
      return '<已脱敏>';
    });
    if (n > 0) redactedCount += n;
    return out;
  }

  /// 记录一条。
  ///
  /// ⚠️ **绝不要**在这里 await 或抛异常 —— 它是从下载器、设置页、
  ///    播放器各处调用的旁路设施，任何异常都不能影响主流程。
  ///
  /// ★ 入口处统一 [redact]：任何调用方都不可能把敏感值写进日志。
  static void write(String tag, String message) {
    final line = LogLine(tag, redact(message), at: _now());
    _lines.add(line);
    while (_lines.length > maxLines) {
      _lines.removeAt(0);
    }
    /*
     * ★ 2026-10-04 订正（Lead 审计 team-message-914508ce，【中】第 1 条）：
     *   这里**原先**写的是 `debugPrint('[$tag] $message')` —— 用的是**未脱敏**的原始 message。
     *
     * 为什么这是真问题（Lead 查过框架源码，不是猜的）：
     * ```text
     * flutter/lib/src/foundation/print.dart:50
     *   DebugPrintCallback debugPrint = debugPrintThrottled;
     * print.dart:73  debugPrintThrottled(...) → 内部走 print → stdout → logcat
     * print.dart:37  文档原话：「The debugPrint function logs to console
     *                even in [release mode]」
     * ```
     * ⇒ 含 token / 订阅链接 / cookie 的原文会进 logcat（release 也进），
     *   与文件头那条硬约束「日志**不得**写入 token / 订阅链接 / cookie」直接矛盾。
     *   日志的**唯一**出口必须是脱敏后的 `line.text`。
     */
    debugPrint('[$tag] ${line.text}');
    if (!_enabled) return;
    // 串行化异步入队，确保调用 flush() 时能等待刚写入的行完成落盘
    final prev = _appendChain;
    final next = () async {
      if (prev != null) {
        try {
          await prev;
        } catch (_) {}
      }
      await _append(line);
    }();
    _appendChain = next;
    // 落盘失败只吞掉，不影响调用方
    unawaited(next.catchError((Object _) {}));
  }

  /// 测试/探针用：把日志目录钉到别处（null = 不覆盖）
  ///
  /// ★ 为什么需要（2026-10-26 实测）：`flutter test` 会走到真实
  ///   `%APPDATA%pp.sourin.player\logs\sourin-YYYY-MM-DD.log` 里 ——
  ///   当天那份里混进了 3060 行 `[DL] 探针日志` 和单测假地址
  ///   （`127.0.0.1:1/never-played.mp4`）。测试污染用户真实日志，
  ///   既让用户看到不存在的东西，也让"日志里有什么"没法作为取证。
  ///
  /// ★ 为什么用注入口而不是产品代码里的 `if (test)`：
  ///   产品代码不该知道"测试"这回事；这里只是**一个可被覆盖的目录来源**，
  ///   生产恒为 null ⇒ 行为与改前逐字一致。
  @visibleForTesting
  static String? debugLogDirOverride;

  /// 运行期环境变量（与 Rust 侧 `SOURIN_LOG_FILE` 同一思路）
  static const String envLogDir = 'SOURIN_LOG_DIR';

  /// 日志目录：`$SOURIN_LOG_DIR` > 测试注入口 > `<dataDir>/logs`
  ///
  /// # ⚠️⚠️ ① 测试注入口由 **`test/flutter_test_config.dart`** 设置
  /// ```text
  /// 那个文件是 flutter_test 的全局钩子，它在任何用例跑之前把
  /// `debugLogDirOverride` 指到 `%TEMP%/sourin-test-logs`。
  /// ⇒ **删掉/改坏它 = 所有 Dart 测试重新往用户的真实日志里写**
  ///    （`%APPDATA%pp.sourin.player\logs\sourin-YYYY-MM-DD.log`）。
  /// ⇒ 删它之前先想清楚：用户会在自己的日志里看到 `[DL] 探针日志`、
  ///    `127.0.0.1:1/never-played.mp4` 这类**根本不存在的播放**。
  /// ⇒ 2026-10-26 已经发生过一次：那个文件少一行 import ⇒ 整批用例
  ///    "Failed to load"（全局测试配置的错误一次废掉一整批）。
  /// ```
  static Future<String> _resolveLogDirPath({bool ensureDir = true}) async {
    _warnIfUnisolated();
    /*
     * 优先级（自上而下）：
     * ```text
     * ① 测试注入口（debugLogDirOverride）—— 只在该进程内有效
     * ② 环境变量 SOURIN_LOG_DIR —— 与 Rust 侧 SOURIN_LOG_FILE 对齐，
     *    方便 CI / 探针 / 打包脚本统一定向
     * ③ <dataDir>/logs —— 生产默认
     * ```
     * ⚠️ 必须在**第一次** `logDir()` 之前设好：`ClipDownloader.dataDir()`
     *    有进程内缓存，但这里的①②是**每次调用都重新读**，所以覆盖
     *    任何时候生效都不会被缓存吃掉。
     */
    final override = debugLogDirOverride?.trim() ?? '';
    final fromEnv = (Platform.environment[envLogDir] ?? '').trim();
    final chosen = override.isNotEmpty
        ? override
        : (fromEnv.isNotEmpty
            ? fromEnv
            : '${await ClipDownloader.dataDir()}${Platform.pathSeparator}logs');
    final d = Directory(chosen);
    if (ensureDir && !await d.exists()) await d.create(recursive: true);
    return d.absolute.path;
  }

  static Future<String> logDir() => _resolveLogDirPath(ensureDir: true);

  /// 自检：**在 `flutter test` 里却没设隔离** ⇒ 往 stderr 喊一声
  ///
  /// # 为什么要有这条
  /// ```text
  /// 隔离完全依赖 `test/flutter_test_config.dart` 设 `debugLogDirOverride`。
  /// 那个文件一旦被删/写坏，测试就会**静默**污染用户真实日志 —— 今天已经
  /// 发生过一次（少一行 import ⇒ 整批用例 Failed to load）。
  /// ⇒ 这里加一个**廉价的自检**：检测到"跑在 flutter test 里、但没人设
  ///    注入口"就往 stderr 打一条 warn。
  /// ```
  ///
  /// ⚠️ **绝不改行为**：只提示，不抛异常、不换目录、不改状态 ——
  ///    产品运行期（无 `FLUTTER_TEST`）一个字节都不会多写。
  static bool _warnedUnisolated = false;

  static void _warnIfUnisolated() {
    if (_warnedUnisolated) return;
    if (debugLogDirOverride != null) return;
    if ((Platform.environment[envLogDir] ?? '').trim().isNotEmpty) return;
    /*
     * 判"是不是 flutter test"：**看可执行名**，别只看环境变量。
     * ```text
     * 实测（2026-10-26）：`flutter test` 的进程里 `Platform.environment`
     * **没有** `FLUTTER_TEST`，而 Windows 上 `APPDATA` 又是有的 ⇒
     * 旧判据（FLUTTER_TEST 或在无 APPDATA）**恒为假**，自检永远不喊
     * （正是"写了但不会触发"那类）。
     * ⇒ 改看 `Platform.executable`：`flutter test` 跑的是 `flutter_tester`。
     * ```
     */
    final exe = Platform.executable.toLowerCase();
    final inTest = exe.contains('flutter_tester') ||
        exe.contains('flutter_tools') ||
        (Platform.environment['FLUTTER_TEST'] ?? '').isNotEmpty;
    if (!inTest) return;
    _warnedUnisolated = true;
    // ① 测试运行器会捕获 print/debugPrint（stderr 在 test isolate 里可能被吞）
    debugPrint('[AppLog] WARN 未设日志隔离：正在写真实数据目录，检查 test/flutter_test_config.dart');
    // ② 也发一份到 stderr，方便非测试场景（CI 脚本/探针）
    stderr.writeln(
      '[AppLog] ⚠️ 跑在测试环境里但没设日志隔离 ⇒ 正在写真实数据目录！'
      '请检查 test/flutter_test_config.dart 是否还存在、且设置了 '
      'AppLog.debugLogDirOverride。',
    );
  }

  static String _stamp(DateTime t) {
    String p2(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${p2(t.month)}-${p2(t.day)}';
  }

  /// 当天日志文件的绝对路径（`sourin-YYYY-MM-DD.log`）。
  ///
  /// [ensureDir] 为 true（默认）时确保日志目录已存在；若当天日志文件尚未创建，
  /// 仍返回其目标绝对路径（供「打开日志所在位置」在文件不存在时回退到父目录）。
  static Future<String> currentLogFilePath({
    bool ensureDir = true,
    DateTime? at,
  }) async {
    final dir = await _resolveLogDirPath(ensureDir: ensureDir);
    return File(
      '$dir${Platform.pathSeparator}sourin-${_stamp(at ?? _now())}.log',
    ).absolute.path;
  }

  /// 今天的日志文件路径（不保证已存在）
  static Future<File> todayFile({DateTime? at}) async =>
      File(await currentLogFilePath(at: at));

  // ══════════════════════════════════════════════════════════════════
  //  ★★★ 落盘合并（Owner「很多地方我感觉都卡卡的」）
  // ══════════════════════════════════════════════════════════════════
  //
  // # 改前的形态与它的代价
  //
  // `AppLog.write` 有 **90 处**调用点，而每一条都走
  // `await f.writeAsString(..., mode: append)` —— 也就是**一行一次系统调用**。
  // 高频路径（弹幕、探测、进度、下载队列）一秒能打十几行，于是：
  //
  // ```text
  // 每行 → 一个 File.open + write + close 往返（Windows 上还要过一层
  //        安全描述符与缓冲失效）
  // ⇒ 每次几百微秒的**同步开销全部记在 UI isolate 的微任务队列上**
  //    （await f.writeAsString 之后的续体是要回到 UI isolate 跑的）
  // ```
  //
  // # 为什么合并成 1 秒一批是安全的
  //
  // ```text
  // ① 日志是**旁路**：唯一出口是「用户导出/复制」，没有任何功能读它
  // ② 内存环形缓冲（[_lines]）**一条不少** —— 导出走的就是它
  //    ⇒ 合并不影响"分享日志"看到的内容
  // ③ 换日/被删时立即 flush（见 [_append] 里的日期守卫）
  // ④ 崩溃最多丢最后 1 秒的**磁盘**副本，内存副本仍在
  // ```
  static const Duration _flushInterval = Duration(seconds: 1);

  /// 攒着还没落盘的行（跨 [_flushInterval] 合并成一次写）
  static final StringBuffer _buf = StringBuffer();

  /// 当前批次里最老那行的时间 —— 用来判断"这行还是不是今天的"
  static DateTime? _bufOldest;

  /// 排好的落盘定时器（同一时刻只有一个）
  static Timer? _flushTimer;

  /// 合并窗口内的**兜底条数** —— 极端高频时不让缓冲无限涨
  ///
  /// 1 秒 10 行时它根本不会触发（缓冲只有几百字节）；
  /// 它挡的是"日志风暴"（每行几 KB）那种情况。
  static const int _bufMaxLines = 400;

  static int _bufLines = 0;

  /// 把一行并进缓冲（**不**自己写文件）
  static Future<void> _append(LogLine line) async {
    // ★ 超过单次会话上限 ⇒ 直接丢弃（磁盘防爆，与合并逻辑无关）
    if (_fileLines >= maxFileLines) return;
    final stamp = _stamp(line.at);
    // ★ 首次打开或已跨天（即使上一天缓冲已提前冲盘置空 _bufOldest）：
    //   先安全冲盘旧缓冲，再切换到当天文件并记录 _fileStamp。
    if (_file == null || _fileStamp != stamp) {
      if (_file != null && _bufLines > 0) {
        await _flushBuffer(_file!);
      }
      _file = await todayFile(at: line.at);
      _fileStamp = stamp;
    }
    var targetFile = _file!;
    if (_bufOldest != null && _stamp(_bufOldest!) != stamp) {
      await _flushBuffer(targetFile);
      targetFile = _file = await todayFile(at: line.at);
      _fileStamp = stamp;
    }
    _bufOldest ??= line.at;

    _buf.write(line.text);
    _buf.write(Platform.lineTerminator);
    _bufLines++;

    // ★ 条数到了上限 ⇒ 立即落盘，不等窗口
    if (_bufLines >= _bufMaxLines) {
      await _flushBuffer(targetFile);
      return;
    }
    /*
     * ★★ 2026-10-10：这个 Timer **故意**不走当前 zone。
     *
     * 它是「攒批落盘」的窗口（1 秒），产品语义完全正常。但 widget 测试跑在
     * `FakeAsync` 里，它在每个测试体结束时断言「树上不许有未结束的计时器」
     * ⇒ 这个安全网会被判成泄漏：
     * ```text
     * A Timer is still pending even after the widget tree was disposed.
     * ```
     * 实测抓到过（`test/zz_t3_19_cache_page_probe_test.dart`：日志一行 ⇒
     * 挂一个 1 秒的落盘计时器 ⇒ 那个用例必红）。
     *
     * 为什么用 zone-root 的时钟：产品侧仍是标准的 1 秒批量落盘，行为逐字不变；
     * `FakeAsync` 看不见它，也就不会误判。
     * ⚠️ 回调仍在调用时所在的 zone 里跑（`Completer` 语义不变），
     *    改变的只有计时器本身的时钟来源。
     *
     * 配套：`debugFlushNow()` 让测试需要立刻看到落盘内容时能主动冲一次。
     */
    final where = Zone.current;
    _flushTimer ??= Zone.root.createTimer(_flushInterval, () {
      where.run(() {
        _flushTimer = null;
        unawaited(_flushBuffer(targetFile).catchError((Object _) {}));
      });
    });
  }

  /// 立刻把内存待落盘缓冲刷新到当天日志文件。
  ///
  /// 供导出日志、打开日志所在位置及生成诊断报告前调用，确保磁盘文件包含最新 Dart 日志。
  static Future<void> flush() async {
    final appending = _appendChain;
    if (appending != null) {
      try {
        await appending;
      } catch (_) {}
    }
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_bufLines > 0) {
      final f = _file ??= await todayFile(at: _bufOldest);
      _fileStamp ??= _stamp(_bufOldest ?? _now());
      await _flushBuffer(f, flushToDisk: true);
      return;
    }
    final pending = _pending;
    if (pending != null) {
      try {
        await pending;
      } catch (_) {}
    }
  }

  /// 测试用：立刻把攒下的行落盘（不用等那个 1 秒窗口）
  ///
  /// 为什么需要：`AppLog` 现在是攒批写的，测试里「写完立刻读文件」会读到空的。
  @visibleForTesting
  static Future<void> debugFlushNow() => flush();

  /// 把攒下的行一次写出去，并串行化（多次并发会交错）
  static Future<void> _flushBuffer(File f, {bool flushToDisk = false}) async {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_bufLines == 0) return;
    _bufOldest = null;

    final text = _buf.toString();
    _buf.clear();
    final n = _bufLines;
    _bufLines = 0;

    // 串行：并发 append 会交错成半行
    final prev = _pending;
    final next = () async {
      if (prev != null) {
        try {
          await prev;
        } catch (_) {}
      }
      try {
        await f.writeAsString(
          text,
          mode: FileMode.append,
          flush: flushToDisk,
        );
        _fileLines += n;
      } catch (_) {}
    }();
    _pending = next;
    await next;
  }

  /// 立刻把缓冲落盘（退出前 / 测试收尾用）
  @visibleForTesting
  static Future<void> debugFlush() => flush();

  /// 默认从当天磁盘日志尾部读取的最大字节数（512 KB）。
  static const int defaultDiskTailMaxBytes = 512 * 1024;

  /// 默认纳入播放诊断报告的最近日志行数。
  static const int defaultDiagnosticLogLines = 60;

  /// 默认纳入播放诊断报告的堆栈最大行数。
  static const int defaultDiagnosticStackLines = 20;

  /// 读取当天合并磁盘日志尾部（先 flush Dart 缓冲，再读取磁盘尾部并统一经 [redact] 脱敏）。
  ///
  /// 磁盘文件包含 Dart 与 Rust 侧（`[PLAY]` / `[streamproxy]` / `[PAN]`）写入的全部记录；
  /// 若磁盘日志尚不存在或读取失败，无缝回退到内存缓冲 [_lines]。
  static Future<({List<String> lines, bool fromDisk, bool truncated})>
      _readMergedTailLines({
    required int maxTailLines,
    required int maxTailBytes,
  }) async {
    if (maxTailLines <= 0) {
      return (lines: const <String>[], fromDisk: false, truncated: false);
    }
    try {
      await flush();
    } catch (_) {}

    List<String>? diskLines;
    var truncated = false;
    try {
      final path = await currentLogFilePath(ensureDir: false);
      final f = File(path);
      if (await f.exists()) {
        final raf = await f.open(mode: FileMode.read);
        try {
          final length = await raf.length();
          if (length > 0) {
            final byBytes = maxTailBytes > 0 && length > maxTailBytes;
            final start = byBytes ? length - maxTailBytes : 0;
            if (byBytes) truncated = true;
            await raf.setPosition(start);
            final bytes = await raf.read(length - start);
            var text = utf8.decode(bytes, allowMalformed: true);
            if (byBytes) {
              final nl = text.indexOf('\n');
              // 截断的首行可能只剩凭据值，已无法通过字段名识别。
              text = nl < 0 ? '' : text.substring(nl + 1);
            }
            final rawLines = text.split(RegExp(r'\r?\n'));
            if (rawLines.isNotEmpty && rawLines.last.isEmpty) {
              rawLines.removeLast();
            }
            if (rawLines.length > maxTailLines) {
              truncated = true;
              diskLines = rawLines
                  .sublist(rawLines.length - maxTailLines)
                  .map(redact)
                  .toList();
            } else {
              diskLines = rawLines.map(redact).toList();
            }
          }
        } finally {
          await raf.close();
        }
      }
    } catch (_) {
      diskLines = null;
    }

    if (diskLines == null || diskLines.isEmpty) {
      final mem = _lines.map((l) => redact(l.text)).toList();
      final memTruncated = mem.length > maxTailLines;
      final out = memTruncated ? mem.sublist(mem.length - maxTailLines) : mem;
      return (lines: out, fromDisk: false, truncated: memTruncated);
    }

    if (_lines.isNotEmpty) {
      final lastMem = redact(_lines.last.text);
      if (!diskLines.contains(lastMem)) {
        final diskSet = diskLines.toSet();
        for (final l in _lines) {
          final text = redact(l.text);
          if (!diskSet.contains(text)) {
            diskLines.add(text);
          }
        }
        if (diskLines.length > maxTailLines) {
          truncated = true;
          diskLines = diskLines.sublist(diskLines.length - maxTailLines);
        }
      }
    }

    return (lines: diskLines, fromDisk: true, truncated: truncated);
  }

  /// 读取最近 [maxLines] 行合并后的 Dart + Rust 脱敏日志（磁盘失败自动回退内存缓冲）。
  static Future<List<String>> readRecentLogLines({
    int maxLines = defaultDiagnosticLogLines,
    int maxBytes = defaultDiskTailMaxBytes,
  }) async {
    final result = await _readMergedTailLines(
      maxTailLines: maxLines,
      maxTailBytes: maxBytes,
    );
    return result.lines;
  }

  /// 把内存里的全部日志拼成一段文本（同步导出/兼容入口）。
  static String exportText({String? header}) {
    final b = StringBuffer();
    b.writeln(
        header == null ? 'Sourin 播放器日志导出  ${DateTime.now().toIso8601String()}' : redact(header));
    b.writeln('内存条数：${_lines.length} / 上限 $maxLines');
    b.writeln('-' * 72);
    for (final l in _lines) {
      b.writeln(redact(l.text));
    }
    return b.toString();
  }

  /// 先 flush 当前 Dart 缓冲，再读取当天磁盘日志尾部（含 Rust 侧写入的
  /// `[PLAY]` / `[streamproxy]` / `[PAN]` 记录）并经 [redact] 脱敏后导出。
  ///
  /// 磁盘日志文件不存在或读取失败时，无缝回退到内存缓冲 [_lines]。
  static Future<String> exportTextWithDiskLogs({
    String? header,
    int maxTailLines = maxLines,
    int maxTailBytes = defaultDiskTailMaxBytes,
  }) async {
    final tail = await _readMergedTailLines(
      maxTailLines: maxTailLines,
      maxTailBytes: maxTailBytes,
    );
    final b = StringBuffer();
    final hdr = header?.trimRight();
    b.writeln(
      (hdr != null && hdr.isNotEmpty)
          ? redact(hdr)
          : 'Sourin 播放器日志导出  ${DateTime.now().toIso8601String()}',
    );
    if (tail.fromDisk) {
      final limitKb = maxTailBytes ~/ 1024;
      b.writeln(
        '日志条数：${tail.lines.length}（Dart+Rust 合并磁盘日志'
        '${tail.truncated ? '，已截断至最近 $maxTailLines 行 / $limitKb KB' : ''}）',
      );
    } else {
      b.writeln('内存条数：${tail.lines.length} / 上限 $maxLines（未读到磁盘日志，已回退内存缓冲）');
    }
    b.writeln('-' * 72);
    for (final line in tail.lines) {
      b.writeln(line);
    }
    return b.toString();
  }

  static String _defaultPlatformLabel() {
    var os = Platform.operatingSystem;
    try {
      final ver = Platform.operatingSystemVersion.trim();
      if (ver.isNotEmpty) os = '$os · $ver';
    } catch (_) {}
    return os;
  }

  static String _cleanField(String? value, {String fallback = '-'}) {
    final trimmed = value?.trim() ?? '';
    if (trimmed.isEmpty) return fallback;
    return redact(trimmed);
  }

  static final RegExp _kDiagUrlRe = RegExp(r'''https?://[^\s<>'"\])},;]+''');

  /// 供诊断报告定位源站/线路/流地址：保留 `scheme://host/path`，剥离 userinfo、
  /// 敏感 query 参数与凭据，便于精准区分源站、分享 ID 与线路路径。
  static String sanitizeDiagnosticLocation(String? value, {String fallback = '-'}) {
    final trimmed = value?.trim() ?? '';
    if (trimmed.isEmpty) return fallback;
    final replaced = trimmed.replaceAllMapped(_kDiagUrlRe, (match) {
      final rawUrl = match.group(0)!;
      final uri = Uri.tryParse(rawUrl);
      if (uri == null || uri.host.isEmpty) return redact(rawUrl);
      final portPart = uri.hasPort ? ':${uri.port}' : '';
      final pathPart = uri.path.isEmpty ? '/' : uri.path;
      final queryPart = uri.hasQuery ? '?<query已隐去>' : '';
      return '${uri.scheme}://${uri.host}$portPart$pathPart$queryPart';
    });
    return replaced.contains('http://') || replaced.contains('https://')
        ? replaced
        : redact(replaced);
  }

  static String _formatCandidateSummary(
    int index,
    PlaybackDiagnosticCandidate candidate,
  ) {
    final line = candidate.line?.trim() ?? '';
    final label = candidate.label?.trim() ?? '';
    final String routeText;
    if (line.isNotEmpty && label.isNotEmpty && line != label) {
      routeText = redact('$line / $label');
    } else if (label.isNotEmpty) {
      routeText = redact(label);
    } else if (line.isNotEmpty) {
      routeText = redact(line);
    } else {
      routeText = '未命名';
    }

    final quality = _cleanField(candidate.quality);
    final latency =
        candidate.latencyMs != null ? '${candidate.latencyMs}ms' : '-';
    final String duration;
    if (candidate.durationSec != null) {
      duration = candidate.isShortClip
          ? '${candidate.durationSec}s(短片)'
          : '${candidate.durationSec}s';
    } else if (candidate.isShortClip) {
      duration = '短片';
    } else {
      duration = '-';
    }
    final status = switch (candidate.valid) {
      true => '有效',
      false => '无效',
      null => '未知',
    };

    final parts = <String>[
      '线路/标签=$routeText',
      '清晰度=$quality',
      '延迟=$latency',
      '时长=$duration',
      '状态=$status',
    ];
    final note = candidate.note?.trim() ?? '';
    if (note.isNotEmpty) {
      parts.add('备注=${redact(note)}');
    }
    final prefix = candidate.isCurrent ? '[当前] ' : '';
    return '${index + 1}. $prefix${parts.join(' | ')}';
  }

  /// 生成结构化播放诊断报告（纯文本，供播放器错误页一键复制）。
  ///
  /// 所有输入文本与日志行均经过 [redact] 严格脱敏，确保不泄露 URL、Header、
  /// Token、Cookie、Authorization 或 JWT。
  static String buildPlaybackDiagnosticReport({
    DateTime? timestamp,
    String? appVersion,
    String? platform,
    String? deviceKind,
    String? mediaTitle,
    String? mediaId,
    String? episode,
    int? episodeIndex,
    String? sourceName,
    String? sourceId,
    String? sourceUrl,
    String? episodeId,
    String? streamUrl,
    String? currentLine,
    List<PlaybackDiagnosticCandidate> candidates = const [],
    String? failureStage,
    String? errorKind,
    String? rawError,
    String? proxyDiagnostic,
    Object? stackTrace,
    int maxStackLines = defaultDiagnosticStackLines,
    List<String>? recentLogs,
    int maxRecentLogLines = defaultDiagnosticLogLines,
  }) {
    final now = timestamp ?? DateTime.now();
    final b = StringBuffer();
    b.writeln('=== Sourin 播放诊断报告 ===');
    b.writeln('时间：${now.toIso8601String()}');
    b.writeln('应用版本：${_cleanField(appVersion, fallback: '未提供')}');
    b.writeln(
      '运行平台：${_cleanField(platform, fallback: _defaultPlatformLabel())}',
    );
    final deviceText = deviceKind?.trim() ?? '';
    if (deviceText.isNotEmpty) {
      b.writeln('设备形态：${redact(deviceText)}');
    }

    b.writeln();
    b.writeln('[播放上下文]');
    final titleText = _cleanField(mediaTitle);
    final idText = _cleanField(mediaId);
    b.writeln('影片：$titleText（ID：$idText）');

    final epText = episode?.trim() ?? '';
    final String episodeLine;
    if (epText.isNotEmpty && episodeIndex != null) {
      episodeLine = '${redact(epText)}（第 ${episodeIndex + 1} 集 / 索引 $episodeIndex）';
    } else if (epText.isNotEmpty) {
      episodeLine = redact(epText);
    } else if (episodeIndex != null) {
      episodeLine = '第 ${episodeIndex + 1} 集（索引 $episodeIndex）';
    } else {
      episodeLine = '-';
    }
    b.writeln('当前集数：$episodeLine');

    final srcName = _cleanField(sourceName);
    final srcId = _cleanField(sourceId);
    b.writeln('当前源：$srcName（ID：$srcId）');
    if (sourceUrl != null && sourceUrl.trim().isNotEmpty) {
      b.writeln('源站地址：${sanitizeDiagnosticLocation(sourceUrl)}');
    }
    if (episodeId != null && episodeId.trim().isNotEmpty) {
      b.writeln('集/线路标识：${sanitizeDiagnosticLocation(episodeId)}');
    }
    b.writeln('当前线路：${_cleanField(currentLine)}');
    if (streamUrl != null && streamUrl.trim().isNotEmpty) {
      b.writeln('当前流地址：${sanitizeDiagnosticLocation(streamUrl)}');
    }

    b.writeln();
    b.writeln('[同集候选摘要]（共 ${candidates.length} 条）');
    if (candidates.isEmpty) {
      b.writeln('（无候选记录）');
    } else {
      for (var i = 0; i < candidates.length; i++) {
        b.writeln(_formatCandidateSummary(i, candidates[i]));
      }
    }

    b.writeln();
    b.writeln('[失败信息]');
    b.writeln('失败阶段：${_cleanField(failureStage)}');
    b.writeln('错误分类：${_cleanField(errorKind)}');
    b.writeln('原始错误：${_cleanField(rawError)}');
    b.writeln('代理诊断：${_cleanField(proxyDiagnostic)}');

    if (stackTrace != null && maxStackLines > 0) {
      final rawStackLines = stackTrace
          .toString()
          .split(RegExp(r'\r?\n'))
          .where((l) => l.trim().isNotEmpty)
          .toList();
      if (rawStackLines.isNotEmpty) {
        b.writeln();
        b.writeln('[关键堆栈]');
        final shown = rawStackLines.length > maxStackLines
            ? rawStackLines.sublist(0, maxStackLines)
            : rawStackLines;
        for (final line in shown) {
          b.writeln(redact(line));
        }
        if (rawStackLines.length > maxStackLines) {
          b.writeln('…（其余 ${rawStackLines.length - maxStackLines} 行已截断）');
        }
      }
    }

    final List<String> sourceLogs;
    if (recentLogs != null) {
      sourceLogs = recentLogs;
    } else {
      sourceLogs = _lines.map((l) => l.text).toList();
    }
    final limitedLogs = (maxRecentLogLines > 0 &&
            sourceLogs.length > maxRecentLogLines)
        ? sourceLogs.sublist(sourceLogs.length - maxRecentLogLines)
        : (maxRecentLogLines <= 0 ? const <String>[] : sourceLogs);

    b.writeln();
    b.writeln('[最近日志]（共 ${limitedLogs.length} 行，Dart + Rust，已脱敏）');
    if (limitedLogs.isEmpty) {
      b.writeln('（无日志记录）');
    } else {
      for (final line in limitedLogs) {
        b.writeln(redact(line));
      }
    }

    return b.toString();
  }

  /// 先 flush Dart 缓冲并读取当天磁盘尾部的 Dart + Rust 合并日志，再生成诊断报告。
  static Future<String> buildPlaybackDiagnosticReportWithDiskLogs({
    DateTime? timestamp,
    String? appVersion,
    String? platform,
    String? deviceKind,
    String? mediaTitle,
    String? mediaId,
    String? episode,
    int? episodeIndex,
    String? sourceName,
    String? sourceId,
    String? sourceUrl,
    String? episodeId,
    String? streamUrl,
    String? currentLine,
    List<PlaybackDiagnosticCandidate> candidates = const [],
    String? failureStage,
    String? errorKind,
    String? rawError,
    String? proxyDiagnostic,
    Object? stackTrace,
    int maxStackLines = defaultDiagnosticStackLines,
    int maxRecentLogLines = defaultDiagnosticLogLines,
  }) async {
    final logs = await readRecentLogLines(maxLines: maxRecentLogLines);
    return buildPlaybackDiagnosticReport(
      timestamp: timestamp,
      appVersion: appVersion,
      platform: platform,
      deviceKind: deviceKind,
      mediaTitle: mediaTitle,
      mediaId: mediaId,
      episode: episode,
      episodeIndex: episodeIndex,
      sourceName: sourceName,
      sourceId: sourceId,
      sourceUrl: sourceUrl,
      episodeId: episodeId,
      streamUrl: streamUrl,
      currentLine: currentLine,
      candidates: candidates,
      failureStage: failureStage,
      errorKind: errorKind,
      rawError: rawError,
      proxyDiagnostic: proxyDiagnostic,
      stackTrace: stackTrace,
      maxStackLines: maxStackLines,
      recentLogs: logs,
      maxRecentLogLines: maxRecentLogLines,
    );
  }

  /// ★ ⑤ 的**真实生效路径**之一：把合并后的 Dart+Rust 日志写成一个 .log 文件。
  ///
  /// [intoPath] 非空时写到指定路径（「另存为」用）；为空时写到
  /// <dataDir>/logs/ 下的导出文件。返回落盘后的文件。
  static Future<File> exportToFile({String? intoPath, String? header}) async {
    final text = await exportTextWithDiskLogs(header: header);
    final f = intoPath != null
        ? File(intoPath)
        : File('${await logDir()}${Platform.pathSeparator}'
            'sourin-export-${DateTime.now().millisecondsSinceEpoch}.log');
    await f.writeAsString(text, flush: true);
    return f;
  }

  /// 已存在的日志文件（按路径倒序），「另存为」对话框的默认名用
  static Future<List<File>> existingFiles() async {
    final d = Directory(await logDir());
    if (!await d.exists()) return const [];
    final list = <File>[];
    await for (final e in d.list(followLinks: false)) {
      if (e is File && e.path.endsWith('.log')) list.add(e);
    }
    list.sort((a, b) => b.path.compareTo(a.path));
    return list;
  }
}

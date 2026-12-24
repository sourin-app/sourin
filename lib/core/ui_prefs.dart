// ═══════════════════════════════════════════════════════════════════════
//  纯前端偏好存储 —— 对齐原版的 localStorage 用法
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么不用 shared_preferences
//
// 原版注释说明了这类数据的性质：
// > 用 localStorage 而非后台库：这是**纯前端展示偏好**，
// > 丢了最多是回到默认源，不值得为它加表和同步。
//
// Flutter 侧的对应物是 `shared_preferences`，但它是一个**平台插件**
// （Windows 上要带 C++ 实现、Android 上要带 Java 实现）——
// 为了存一个"上次选了哪个播放源"而增加安装包体积不划算
// （硬指标③要求 Windows <50MB）。
//
// 用数据目录下的一个 JSON 文件即可：
// ```text
// ① 零依赖 —— 不增加任何平台代码
// ② 所有平台行为一致 —— 不存在插件实现差异
// ③ 数据在应用数据目录里，跟其它状态放一起，便于用户备份/清理
// ```
//
// # 同步 API
//
// 启动时一次性读进内存，之后读写都是内存操作（写入异步落盘）。
// 调用方（UI）拿到的是同步接口 —— 这正是 localStorage 的用法，
// 原版代码里就是 `localStorage.getItem(...)` 直接用在渲染路径上。
//
// ⚠️ 但**必须**先 `await UiPrefs.load(dir)` 再用，否则读到空值。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;

/// 敏感 UI 偏好的安全存储后端抽象（例如 Rust 侧钥匙串/加密凭据存储）
abstract class UiSecretBackend {
  Future<String?> get(String key);
  Future<void> set(String key, String value);
  Future<void> delete(String key);
}

/// 纯前端偏好（键值对）
class UiPrefs {
  UiPrefs._();

  static const danmakuAppSecretKey = 'dsh.danmaku.appSecret';

  /// 敏感偏好键 → Rust 安全存储键（白名单前缀 `ui.`）
  static const Map<String, String> secretKeyMapping = <String, String>{
    danmakuAppSecretKey: 'ui.danmaku.appSecret',
    danmakuTokenKey: 'ui.danmaku.endpoint.token',
    danmakuProxyUrlKey: 'ui.danmaku.proxy.url',
  };

  static Map<String, String> _data = {};
  static File? _file;
  static bool _dirty = false;
  static Future<void>? _writing;
  static int _generation = 0;

  static UiSecretBackend? _secretBackend;
  static final Set<String> _loadedPlaintextSecretKeys = <String>{};
  static final Map<String, int> _secretKeyMutationSeq = <String, int>{};
  static Future<void>? _secretWriteChain;

  /// 挂载或卸载安全存储后端。
  ///
  /// 挂载后：
  /// - `_flush()` 落盘 `ui-prefs.json` 时自动剔除 [secretKeyMapping] 中的敏感键；
  /// - `set()` / `remove()` 命中敏感键时异步同步写入/删除安全存储后端；
  /// - 启动后调用 [hydrateSecrets] 完成旧明文迁移抹除与安全凭据回填。
  /// 未挂载（如纯 Dart/Flutter 单元测试环境）时保持既有明文行为不变。
  static void attachSecretBackend(UiSecretBackend? backend) {
    _secretBackend = backend;
  }

  /// 是否已挂载安全存储后端
  static bool get hasSecretBackend => _secretBackend != null;

  // Only saved connection settings invalidate service requests. A monotonic
  // revision also rejects A -> B -> A while an old response is in flight.
  static int _danmakuConnectionRevision = 0;
  static int get danmakuConnectionRevision => _danmakuConnectionRevision;
  static final _danmakuConnectionListeners = <void Function()>{};
  static void addDanmakuConnectionListener(void Function() listener) =>
      _danmakuConnectionListeners.add(listener);
  static void removeDanmakuConnectionListener(void Function() listener) =>
      _danmakuConnectionListeners.remove(listener);

  static bool _isDanmakuConnectionKey(String key) => const {
    danmakuEndpointKey,
    danmakuTokenKey,
    danmakuProxyModeKey,
    danmakuProxyUrlKey,
    'dsh.danmaku.appId',
    danmakuAppSecretKey,
  }.contains(key);

  static void _notifyDanmakuConnectionChanged() {
    _danmakuConnectionRevision++;
    for (final listener in _danmakuConnectionListeners.toList()) {
      listener();
    }
  }

  static const int kWorkPrefPrefixMaxEntries = 200;
  static const List<String> _kBoundedWorkPrefixes = <String>[
    'dsh.srcpref.',
    'dsh.workpref.',
    'dsh.order.',
  ];
  static const List<int> _replaceBackoffMs = <int>[20, 50, 120, 250];
  static int _tmpSeq = 0;

  static String? _boundedPrefixOf(String key) {
    for (final prefix in _kBoundedWorkPrefixes) {
      if (key.startsWith(prefix)) return prefix;
    }
    return null;
  }

  static void _touchBoundedKey(String key) {
    if (_boundedPrefixOf(key) == null) return;
    final existing = _data.remove(key);
    if (existing != null) {
      _data[key] = existing;
    }
  }

  static int _evictBoundedPrefix(String prefix) {
    final matched = <String>[];
    for (final k in _data.keys) {
      if (k.startsWith(prefix)) matched.add(k);
    }
    final overflow = matched.length - kWorkPrefPrefixMaxEntries;
    if (overflow <= 0) return 0;
    for (var i = 0; i < overflow; i++) {
      _data.remove(matched[i]);
    }
    return overflow;
  }

  static int _evictAllBoundedPrefixes() {
    var removed = 0;
    for (final prefix in _kBoundedWorkPrefixes) {
      removed += _evictBoundedPrefix(prefix);
    }
    return removed;
  }

  /// 是否已加载
  static bool get isLoaded => _file != null;

  /// 测试专用：清空内存里的偏好（不碰磁盘文件）
  ///
  /// 为什么需要：`_data` 是 static，同一个 isolate 里多个测试文件会互相
  /// 看到对方写过的键；单测要的是"从空开始"的确定性。
  static void debugResetForTest([Map<String, String>? data]) {
    _generation++;
    _cancelScheduledFlush();
    _data = <String, String>{...?data};
    _evictAllBoundedPrefixes();
    _file = null;
    _dirty = false;
    _secretBackend = null;
    _loadedPlaintextSecretKeys.clear();
    _secretKeyMutationSeq.clear();
    _secretWriteChain = null;
    // An already-started write retains ownership until its captured file settles.
    _notifyDanmakuConnectionChanged();
  }

  /// 从数据目录加载
  ///
  /// # 失败不抛 —— 偏好丢了不该让应用起不来
  ///
  /// 文件损坏 / 权限不足时降级成"空偏好"：
  /// 表现是"上次选的播放源没记住"，而不是白屏。
  static Future<void> load(String dataDir) async {
    final generation = ++_generation;
    _cancelScheduledFlush();
    await flush();
    if (generation != _generation) return;
    final f = File('$dataDir${Platform.pathSeparator}ui-prefs.json');
    _file = f;
    _dirty = false;
    _loadedPlaintextSecretKeys.clear();
    _secretKeyMutationSeq.clear();
    try {
      if (await f.exists()) {
        final txt = await f.readAsString();
        if (generation != _generation) return;
        final m = jsonDecode(txt);
        if (m is Map) {
          _data = m.map((k, v) => MapEntry(k.toString(), v.toString()));
          _loadedPlaintextSecretKeys.addAll(
            _data.keys.where(secretKeyMapping.containsKey),
          );
          if (_evictAllBoundedPrefixes() > 0) {
            _dirty = true;
            _flushSoon();
          }
        }
      }
    } catch (e) {
      if (generation != _generation) return;
      // 损坏 → 用空偏好继续（不删文件，用户可能想自己看看）
      debugLog('偏好文件读取失败（降级为空）: $e');
      _data = {};
      _loadedPlaintextSecretKeys.clear();
    }
    if (generation == _generation) _notifyDanmakuConnectionChanged();
  }

  /// 启动期敏感凭据无感迁移与回填：
  /// ① 若 `ui-prefs.json` 中曾存在旧明文敏感键，迁移写入安全后端，
  ///    迁移成功后触发落盘抹除磁盘明文；
  /// ② 对内存中缺失的敏感键，从安全后端读回并回填内存（若有变化通知监听者）。
  static Future<void> hydrateSecrets() async {
    final backend = _secretBackend;
    if (backend == null) return;
    final generation = _generation;
    var migratedAny = false;
    var changedAny = false;

    for (final entry in secretKeyMapping.entries) {
      if (generation != _generation || !identical(_secretBackend, backend)) {
        return;
      }
      final prefKey = entry.key;
      final secretKey = entry.value;
      final hadPlaintextOnDisk = _loadedPlaintextSecretKeys.contains(prefKey);
      final startSeq = _secretKeyMutationSeq[prefKey] ?? 0;
      final current = _data[prefKey];

      if (current != null && current.isNotEmpty) {
        try {
          await backend.set(secretKey, current);
          if (generation != _generation ||
              !identical(_secretBackend, backend)) {
            return;
          }
          if (hadPlaintextOnDisk) {
            migratedAny = true;
          }
        } catch (e) {
          // 脱敏记录：仅输出键名与异常类型，绝不暴露凭据值
          debugLog('安全凭据迁移失败 ($secretKey): ${e.runtimeType}');
        }
        continue;
      }

      if (hadPlaintextOnDisk) {
        if ((_secretKeyMutationSeq[prefKey] ?? 0) == startSeq) {
          _data.remove(prefKey);
        }
        migratedAny = true;
      }

      try {
        final stored = await backend.get(secretKey);
        if (generation != _generation || !identical(_secretBackend, backend)) {
          return;
        }
        if ((_secretKeyMutationSeq[prefKey] ?? 0) != startSeq) {
          continue;
        }
        if (stored != null && stored.isNotEmpty && _data[prefKey] != stored) {
          _data[prefKey] = stored;
          changedAny = true;
        }
      } catch (e) {
        debugLog('安全凭据读取失败 ($secretKey): ${e.runtimeType}');
      }
    }

    if (generation != _generation || !identical(_secretBackend, backend)) {
      return;
    }
    if (changedAny) {
      _notifyDanmakuConnectionChanged();
    }
    if (migratedAny && _file != null) {
      _dirty = true;
      await flush();
    }
  }

  /// 返回当前全部偏好键的只读快照（供迁移与静默清理遍历使用）。
  static List<String> get keys => _data.keys.toList(growable: false);

  /// 读一个键（不存在返回 null）
  static String? get(String key) {
    final value = _data[key];
    if (value != null) _touchBoundedKey(key);
    return value;
  }

  /// 写一个键
  ///
  /// 立即改内存（UI 下一次读就能看到），落盘是异步的 ——
  /// 调用方不需要 await（与 localStorage 的同步语义一致）。
  static void set(String key, String value) {
    final boundedPrefix = _boundedPrefixOf(key);
    if (_data[key] == value) {
      if (boundedPrefix != null) _touchBoundedKey(key);
      return;
    }
    if (boundedPrefix != null) _data.remove(key);
    _data[key] = value;
    if (boundedPrefix != null) {
      _evictBoundedPrefix(boundedPrefix);
    }
    final secretKey = secretKeyMapping[key];
    if (secretKey != null) {
      _secretKeyMutationSeq[key] = (_secretKeyMutationSeq[key] ?? 0) + 1;
      final backend = _secretBackend;
      if (backend != null) {
        _enqueueSecretWrite(
          backend: backend,
          secretKey: secretKey,
          value: value,
        );
        if (_loadedPlaintextSecretKeys.contains(key)) {
          _dirty = true;
          _flushSoon();
        }
      } else {
        _dirty = true;
        _flushSoon();
      }
    } else {
      _dirty = true;
      _flushSoon();
    }
    if (_isDanmakuConnectionKey(key)) _notifyDanmakuConnectionChanged();
  }

  /// 删一个键
  static void remove(String key) {
    if (!_data.containsKey(key)) return;
    _data.remove(key);
    final secretKey = secretKeyMapping[key];
    if (secretKey != null) {
      _secretKeyMutationSeq[key] = (_secretKeyMutationSeq[key] ?? 0) + 1;
      final backend = _secretBackend;
      if (backend != null) {
        _enqueueSecretWrite(
          backend: backend,
          secretKey: secretKey,
          value: null,
        );
        if (_loadedPlaintextSecretKeys.contains(key)) {
          _dirty = true;
          _flushSoon();
        }
      } else {
        _dirty = true;
        _flushSoon();
      }
    } else {
      _dirty = true;
      _flushSoon();
    }
    if (_isDanmakuConnectionKey(key)) _notifyDanmakuConnectionChanged();
  }

  static void _enqueueSecretWrite({
    required UiSecretBackend backend,
    required String secretKey,
    required String? value,
  }) {
    final generation = _generation;
    final previous = _secretWriteChain ?? Future<void>.value();
    late final Future<void> next;
    next = previous.then((_) async {
      if (generation != _generation || !identical(_secretBackend, backend)) {
        return;
      }
      try {
        if (value == null || value.isEmpty) {
          await backend.delete(secretKey);
        } else {
          await backend.set(secretKey, value);
        }
      } catch (e) {
        // 脱敏告警：绝不打印凭据值，不产生未捕获异步异常
        debugLog('安全凭据写入失败 ($secretKey): ${e.runtimeType}');
      }
    });
    _secretWriteChain = next;
    unawaited(
      next.whenComplete(() {
        if (identical(_secretWriteChain, next)) {
          _secretWriteChain = null;
        }
      }),
    );
  }

  static Timer? _pending;

  static void _cancelScheduledFlush() {
    _pending?.cancel();
    _pending = null;
  }

  /// 合并短时间内的多次写入
  ///
  /// 为什么：用户快速切几个播放源会触发多次写。
  /// 每次都落盘是浪费（且可能写坏 —— 两个异步写重叠）。
  static void _flushSoon() {
    if (_file == null || _pending != null || _writing != null) return;
    _pending = Timer(const Duration(milliseconds: 300), () {
      _pending = null;
      unawaited(flush());
    });
  }

  /// 立刻落盘（退出前调一次，或测试里用）
  static Future<void> flush() {
    _cancelScheduledFlush();
    final writing = _writing;
    final Future<void> fileFuture;
    if (writing != null) {
      fileFuture = writing;
    } else if (!_dirty || _file == null) {
      fileFuture = Future<void>.value();
    } else {
      final completion = Completer<void>();
      _writing = completion.future;
      unawaited(_writeDirty(completion));
      fileFuture = completion.future;
    }
    final secretFuture = _secretWriteChain;
    if (secretFuture == null) return fileFuture;
    return Future.wait<void>([fileFuture, secretFuture]).then((_) {});
  }

  static String _serializeDataForDisk() {
    if (_secretBackend == null) {
      return jsonEncode(_data);
    }
    final sanitized = <String, String>{};
    for (final entry in _data.entries) {
      if (secretKeyMapping.containsKey(entry.key)) continue;
      sanitized[entry.key] = entry.value;
    }
    return jsonEncode(sanitized);
  }

  static Future<void> _writeDirty(Completer<void> completion) async {
    try {
      while (_dirty && _file != null) {
        final file = _file!;
        final generation = _generation;
        final scrubbedSecrets = _secretBackend != null;
        final snapshot = _serializeDataForDisk();
        _dirty = false;
        try {
          await _writeAtomically(file, snapshot);
          if (scrubbedSecrets && generation == _generation) {
            _loadedPlaintextSecretKeys.clear();
          }
        } catch (e) {
          debugLog('偏好落盘失败: $e');
          if (generation == _generation) {
            // Keep the snapshot retryable, but do not loop on a failing device.
            _dirty = true;
            break;
          }
        }
      }
    } finally {
      _writing = null;
      completion.complete();
    }
  }

  static Future<void> _writeAtomically(File target, String snapshot) async {
    final String targetPath;
    try {
      targetPath = target.path;
    } on UnimplementedError {
      // 测试注入的 Fake File 仅覆写 writeAsString，沿用其写入契约。
      await target.writeAsString(snapshot, flush: true);
      return;
    }
    if (targetPath.isEmpty) {
      await target.writeAsString(snapshot, flush: true);
      return;
    }
    final tmp = File('$targetPath.$pid.${_tmpSeq++}.tmp');
    try {
      await tmp.writeAsString(snapshot, flush: true);
    } catch (_) {
      await _tryDeleteTemp(tmp);
      rethrow;
    }
    Object? renameErr;
    for (var attempt = 0; attempt <= _replaceBackoffMs.length; attempt++) {
      try {
        await tmp.rename(target.path);
        return;
      } catch (e) {
        renameErr = e;
        if (attempt < _replaceBackoffMs.length) {
          await Future<void>.delayed(
            Duration(milliseconds: _replaceBackoffMs[attempt]),
          );
        }
      }
    }
    try {
      final bytes = await tmp.readAsBytes();
      final raf = await target.open(mode: FileMode.write);
      try {
        await raf.writeFrom(bytes);
        await raf.flush();
      } finally {
        await raf.close();
      }
      await _tryDeleteTemp(tmp);
      debugLog('偏好原子替换退化为原地写（rename 被占用）: $renameErr');
    } catch (_) {
      await _tryDeleteTemp(tmp);
      rethrow;
    }
  }

  static Future<void> _tryDeleteTemp(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  // ── 播放源偏好（原版 `dsh.srcpref.<provider>:<id>`）──

  /// 规范化作品名，用作跨源选源/选线偏好主键
  static String normalizeWorkPrefTitle(String raw) => raw
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[\s《》「」『』【】\[\]()（）:：·\-_—]+'), '');

  static String _nativeId(String provider, String id) {
    final raw = id.trim();
    final prefix = '$provider:';
    return raw.startsWith(prefix) ? raw.substring(prefix.length).trim() : raw;
  }

  /// 读某作品记住的播放源 code；旧版键仍可回读。
  static String sourcePref(String provider, String id) {
    final p = provider.trim();
    return get('dsh.srcpref.$p:${_nativeId(p, id)}') ??
        get('dsh.srcpref.$provider:$id') ?? '';
  }

  /// 记住某作品的播放源 code，并立即触发异步落盘（避免移动端选完几秒杀后台丢失）
  static void setSourcePref(String provider, String id, String code) {
    final p = provider.trim();
    final m = _nativeId(p, id);
    if (p.isEmpty || m.isEmpty) return;
    final key = 'dsh.srcpref.$p:$m';
    final trimmed = code.trim();
    if (trimmed.isEmpty) {
      remove(key);
    } else {
      set(key, trimmed);
    }
    unawaited(flush());
  }

  /// 读某作品跨源记住的偏好（源 provider、条目 mediaId、线路 lineCode）
  static ({String provider, String mediaId, String lineCode})? workSourcePref(
    String normalizedTitle,
  ) {
    final norm = normalizeWorkPrefTitle(normalizedTitle);
    if (norm.isEmpty) return null;
    final raw = get('dsh.workpref.$norm');
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final provider = (decoded['p']?.toString() ?? '').trim();
      final mediaId = (decoded['m']?.toString() ?? '').trim();
      if (provider.isEmpty || mediaId.isEmpty) return null;
      final lineCode = (decoded['l']?.toString() ?? '').trim();
      return (provider: provider, mediaId: mediaId, lineCode: lineCode);
    } on FormatException {
      debugLog('作品跨源偏好解析失败（按空处理）');
      return null;
    }
  }

  /// 记住某作品跨源选定的源与线路，并立即触发异步落盘
  static void setWorkSourcePref(
    String normalizedTitle, {
    required String provider,
    required String mediaId,
    String? lineCode,
  }) {
    final norm = normalizeWorkPrefTitle(normalizedTitle);
    final p = provider.trim();
    final m = _nativeId(p, mediaId);
    if (norm.isEmpty || p.isEmpty || m.isEmpty) return;
    final explicitLine = (lineCode ?? '').trim();
    final existing = workSourcePref(norm);
    final direct = sourcePref(p, m).trim();
    final effectiveLine = explicitLine.isNotEmpty
        ? explicitLine
        : direct.isNotEmpty
            ? direct
            : existing?.provider == p && existing?.mediaId == m
                ? existing!.lineCode
                : '';
    if (explicitLine.isNotEmpty) set('dsh.srcpref.$p:$m', explicitLine);
    set(
      'dsh.workpref.$norm',
      jsonEncode(<String, String>{
        'p': p,
        'm': m,
        if (effectiveLine.isNotEmpty) 'l': effectiveLine,
      }),
    );
    unawaited(flush());
  }

  // 排序中可能含临时地址，只保留摘要，不保存播放链接或原始集标识。
  static String _orderId(String value) => sha256.convert(utf8.encode(value)).toString();

  static void rememberPlaybackOrder(String scope, Iterable<String> codes) {
    final ids = codes.take(128).map(_orderId).toList();
    if (ids.length < 2) return;
    set('dsh.order.${_orderId(scope)}', jsonEncode(ids));
    unawaited(flush());
  }

  static List<String> playbackOrder(String scope, Iterable<String> codes) {
    final raw = get('dsh.order.${_orderId(scope)}');
    if (raw == null) return const [];
    try {
      final saved = jsonDecode(raw);
      if (saved is! List) return const [];
      final available = {for (final code in codes) _orderId(code): code};
      return [
        for (final id in saved)
          if (available.remove(id) case final String code) code,
        ...available.values,
      ];
    } on FormatException {
      return const [];
    }
  }

  // ── 首页选中的源（原版 `dsh.homeSource`）──

  /// 存储键 —— **故意与原版同名**
  ///
  /// # 为什么必须是**独立的键**（原版注释专门解释了）
  ///
  /// > 它和播放偏好（`dsh.playprefs`）没关系。混在一起的话，
  /// > 「清空播放偏好」会顺带把首页选中的源也清掉 ——
  /// > 那是两件不相干的事。
  ///
  /// 所以**不要**把它塞进 `dsh.srcpref.*` 那个命名空间
  /// （那是"某作品用哪个播放线路"，与"首页看哪个内容源"完全是两回事）。
  static const homeSourceKey = 'dsh.homeSource';

  /// 首页当前选中的内容源 id（空串 = 没选过 / 已失效）
  static String get homeSource => _data[homeSourceKey] ?? '';

  /// 记住首页选中的内容源
  ///
  /// ⚠️ 传空串 = **清除**（与原版 `removeItem` 等价）。
  ///    不能直接 `set(key, '')` —— `set` 会把空串**存进去**
  ///    （而 `_data[key] ?? ''` 读出来也是空串，看起来一样，
  ///     但文件里会留一个 `"dsh.homeSource": ""` 的垃圾键）。
  static void setHomeSource(String id) {
    if (id.isEmpty) {
      remove(homeSourceKey);
    } else {
      set(homeSourceKey, id);
    }
  }

  static const homeModeKey = 'dsh.homeMode';

  static String get homeMode => _data[homeModeKey] ?? 'classic';

  static void setHomeMode(String mode) {
    final normalized = mode.trim();
    if (normalized.isEmpty || normalized == 'classic') {
      remove(homeModeKey);
    } else {
      set(homeModeKey, normalized);
    }
  }

  static const homeClickActionKey = 'dsh.homeClickAction';

  static String get homeClickAction => _data[homeClickActionKey] ?? 'autoPlay';

  static void setHomeClickAction(String action) {
    final normalized = action.trim();
    if (normalized.isEmpty || normalized == 'autoPlay') {
      remove(homeClickActionKey);
    } else {
      set(homeClickActionKey, normalized);
    }
  }

  /// 界面交互模式兜底覆写键：'auto'（默认，移除键） / 'touch' / 'tv'
  static const uiModeKey = 'dsh.uiMode';

  /// 当前持久化的界面模式，未知值回落为 'auto'
  static String get uiMode {
    final raw = _data[uiModeKey]?.trim();
    if (raw == 'touch' || raw == 'tv') return raw!;
    return 'auto';
  }

  /// 写入界面模式：'auto' 或未知/空值移除键，仅持久化 'touch' / 'tv'
  static void setUiMode(String mode) {
    final normalized = mode.trim();
    if (normalized == 'touch' || normalized == 'tv') {
      set(uiModeKey, normalized);
    } else {
      remove(uiModeKey);
    }
  }

  // ══════════════════════════════════════════════════════════════════
  //  ★★★ Owner 第 12 条：自定义直播源分组
  // ══════════════════════════════════════════════════════════════════

  /// 存储键（**故意不复用** dsh.srcpref.* 命名空间）
  ///
  /// # 为什么不塞进 dsh.srcpref.*
  /// ```text
  /// dsh.srcpref.<provider>:<id> 的语义是「**某作品**用哪个播放线路」，
  /// 与本条「**直播源**怎么分组」完全不相干 —— 同 [homeSourceKey] 的注释：
  /// 混在一起的话，「清空播放偏好」会顺带把分组也清掉。
  /// ```
  static const liveSourceGroupsKey = 'live_source_groups';

  /// 读全部直播源分组：分组名 → 源 id 列表
  ///
  /// # 返回值的形态（对外契约）
  /// ```text
  /// · 没存过 / 存的是垃圾 ⇒ 返回**空 Map**（不是 null）——
  ///   调用方只需判 isEmpty，不必再处理 null。
  /// · 值的顺序**保留**（用户建组的顺序 / 组内源的顺序都有意义）。
  /// · 一个源是否只能属于一个组？**本层不强制** —— 不做去重、不做互斥，
  ///   那是编辑 UI 的职责（数据层保持如实存取，便于将来放宽）。
  /// ```
  ///
  /// # ★ 向前兼容（Lead 明确要求）
  /// ```text
  /// 存的是 JSON **对象**（不是数组）⇒ 以后要加字段（组的颜色 / 排序权重）
  /// 时只需新增**键**：老版本读到不认识的键会**忽略**，
  /// 新版本读到老数据也能跑（缺的键用默认值）。
  /// ⚠️ 所以解析必须**逐键宽松**：任何一个键坏了只丢那个键，
  ///    **不**让整份数据作废（否则手改坏一个字符 ⇒ 用户分组全没了）。
  /// ```
  static Map<String, List<String>> liveSourceGroups() {
    final raw = _data[liveSourceGroupsKey];
    if (raw == null || raw.isEmpty) return <String, List<String>>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, List<String>>{};
      final out = <String, List<String>>{};
      decoded.forEach((k, v) {
        // ⚠️ 逐键宽松：坏的那一项跳过，其余照收（见上面的向前兼容说明）
        if (k is! String || k.isEmpty) return;
        if (v is! List) return;
        out[k] = [
          for (final e in v)
            if (e is String && e.isNotEmpty) e,
        ];
      });
      return out;
    } catch (e) {
      debugLog('直播分组解析失败（按空处理，不炸）: $e');
      return <String, List<String>>{};
    }
  }

  /// 写全部直播源分组（整体覆盖）
  ///
  /// ⚠️ 传空 Map = **清除键**（与 [setHomeSource] 同一条纪律：不留垃圾键）。
  static void setLiveSourceGroups(Map<String, List<String>> groups) {
    if (groups.isEmpty) {
      remove(liveSourceGroupsKey);
      return;
    }
    set(liveSourceGroupsKey, jsonEncode(groups));
  }

  // ══════════════════════════════════════════════════════════════════
  //  ★★★ 直播分组 v2：按**频道**而不是按源
  // ══════════════════════════════════════════════════════════════════
  //
  // # 为什么必须换模型（Owner 原话）
  // ```text
  // > 我要的是自建分组可以选择直播源下的具体的直播的房间，而不是选择直播源
  // > 这是错误的
  // ```
  // v1（[liveSourceGroupsKey]）的成员是**源 id**，一个分组只能表达
  // 「这个源的全部频道」—— 而直播源动辄 20~48 个台，用户想挑的是其中几个。
  //
  // # 为什么是**新增一个键**而不是原地改格式
  // ```text
  // ① 用户机器上已经有 v1 数据（真实 ui-prefs.json 里就有）。
  //    原地改格式 ⇒ 老数据解析失败 ⇒ 用户分组**静默消失**。
  // ② 两个键可以**共存**：读的时候 v2 优先、v1 兜底（见
  //    `lib/ui/live_page.dart` 的 `resolveLiveGroupMembers`）。
  //    ⇒ 老分组照旧能用，用户在新界面里改一次就自然升级成 v2。
  // ③ 回退成本 = 删掉 v2 的键，v1 原样还在（不破坏性）。
  // ```

  /// 存储键：按**频道**分组的直播分组
  ///
  /// 值形如 `{"常看": [{"p":"<源 id>","c":"<频道 id>"}, …]}`
  /// ⚠️ 用占位符而不是真实台名做例子 —— 仓库有站名/台名门禁（t98），
  ///    注释里的举例也算命中。
  static const liveChannelGroupsKey = 'live_channel_groups';

  /// 读全部「按频道」分组：分组名 → 频道引用列表
  ///
  /// # 契约（与 [liveSourceGroups] 同一套纪律）
  /// ```text
  /// · 没存过 / 整份是垃圾 ⇒ **空 Map**（不是 null）
  /// · 逐键宽松：某个组坏了只丢那个组，不让整份作废
  /// · 逐项宽松：某个频道引用坏了只丢那项（手改坏一个字符不会清空分组）
  /// · 顺序保留（组的顺序 / 组内频道的顺序都有意义）
  /// ```
  static Map<String, List<LiveChannelRef>> liveChannelGroups() {
    final raw = _data[liveChannelGroupsKey];
    if (raw == null || raw.isEmpty) return <String, List<LiveChannelRef>>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, List<LiveChannelRef>>{};
      final out = <String, List<LiveChannelRef>>{};
      decoded.forEach((k, v) {
        if (k is! String || k.isEmpty) return;
        if (v is! List) return;
        final members = <LiveChannelRef>[];
        for (final e in v) {
          final ref = LiveChannelRef.tryParse(e);
          if (ref != null) members.add(ref);
        }
        out[k] = members;
      });
      return out;
    } catch (e) {
      debugLog('直播频道分组解析失败（按空处理，不炸）: $e');
      return <String, List<LiveChannelRef>>{};
    }
  }

  /// 写全部「按频道」分组（整体覆盖）
  ///
  /// ⚠️ 传空 Map = **清除键**（同 [setLiveSourceGroups]：不留垃圾键）。
  static void setLiveChannelGroups(Map<String, List<LiveChannelRef>> groups) {
    if (groups.isEmpty) {
      remove(liveChannelGroupsKey);
      return;
    }
    set(
      liveChannelGroupsKey,
      jsonEncode({
        for (final e in groups.entries)
          e.key: [for (final r in e.value) r.toJson()],
      }),
    );
  }

  /// 存储键：直播自定义分组的平台/分类扩展规则（v3，与 v1/v2 共存向后兼容）
  static const liveCatalogGroupRulesKey = 'live_catalog_group_rules';

  /// 读全部直播分组的平台/分类规则：分组名 → 规则列表
  static Map<String, List<LiveCatalogGroupRule>> liveCatalogGroupRules() {
    final raw = _data[liveCatalogGroupRulesKey];
    if (raw == null || raw.isEmpty) {
      return <String, List<LiveCatalogGroupRule>>{};
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, List<LiveCatalogGroupRule>>{};
      final out = <String, List<LiveCatalogGroupRule>>{};
      decoded.forEach((k, v) {
        if (k is! String || k.isEmpty) return;
        if (v is! List) return;
        final list = <LiveCatalogGroupRule>[];
        final seen = <String>{};
        for (final item in v) {
          final parsed = LiveCatalogGroupRule.tryParse(item);
          if (parsed != null && seen.add(parsed.key)) {
            list.add(parsed);
          }
        }
        out[k] = list;
      });
      return out;
    } catch (e) {
      debugLog('直播分组目录规则解析失败（按空处理，不炸）: $e');
      return <String, List<LiveCatalogGroupRule>>{};
    }
  }

  /// 写全部直播分组的平台/分类规则（整体覆盖；空 Map 清除键）
  static void setLiveCatalogGroupRules(
    Map<String, List<LiveCatalogGroupRule>> rules,
  ) {
    final nonEmpty = <String, List<Map<String, String>>>{};
    for (final e in rules.entries) {
      if (e.key.isEmpty || e.value.isEmpty) continue;
      final seen = <String>{};
      final items = <Map<String, String>>[];
      for (final r in e.value) {
        if (r.provider.isEmpty) continue;
        if (seen.add(r.key)) {
          items.add(r.toJson());
        }
      }
      if (items.isNotEmpty) {
        nonEmpty[e.key] = items;
      }
    }
    if (nonEmpty.isEmpty) {
      remove(liveCatalogGroupRulesKey);
      return;
    }
    set(liveCatalogGroupRulesKey, jsonEncode(nonEmpty));
  }

  static const livePinnedChannelsKey = 'live_pinned_channels';

  static List<LiveChannelRef> livePinnedChannels() {
    final raw = _data[livePinnedChannelsKey];
    if (raw == null || raw.isEmpty) return <LiveChannelRef>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <LiveChannelRef>[];
      final seen = <String>{};
      final out = <LiveChannelRef>[];
      for (final item in decoded) {
        final ref = LiveChannelRef.tryParse(item);
        if (ref != null && seen.add(ref.key)) {
          out.add(ref);
        }
      }
      return out;
    } catch (e) {
      debugLog('直播置顶解析失败（按空处理）: $e');
      return <LiveChannelRef>[];
    }
  }

  static void setLivePinnedChannels(List<LiveChannelRef> channels) {
    final seen = <String>{};
    final deduped = <LiveChannelRef>[];
    for (final ref in channels) {
      if (ref.provider.isEmpty || ref.channelId.isEmpty) continue;
      if (seen.add(ref.key)) deduped.add(ref);
    }
    if (deduped.isEmpty) {
      remove(livePinnedChannelsKey);
      return;
    }
    set(
      livePinnedChannelsKey,
      jsonEncode([for (final r in deduped) r.toJson()]),
    );
  }

  static bool isLiveChannelPinned(LiveChannelRef ref) =>
      livePinnedChannels().contains(ref);

  static bool toggleLivePinnedChannel(LiveChannelRef ref) {
    final current = livePinnedChannels();
    final idx = current.indexOf(ref);
    if (idx >= 0) {
      current.removeAt(idx);
      setLivePinnedChannels(current);
      return false;
    }
    current.add(ref);
    setLivePinnedChannels(current);
    return true;
  }

  static const liveLastWatchedKey = 'live_last_watched';

  static LiveLastWatched? liveLastWatched() {
    final raw = _data[liveLastWatchedKey];
    if (raw == null || raw.isEmpty) return null;
    try {
      return LiveLastWatched.tryParse(jsonDecode(raw));
    } catch (e) {
      debugLog('上次观看直播解析失败（按空处理）: $e');
      return null;
    }
  }

  static void setLiveLastWatched(LiveLastWatched? value) {
    if (value == null || value.provider.isEmpty || value.channelId.isEmpty) {
      remove(liveLastWatchedKey);
      return;
    }
    set(liveLastWatchedKey, jsonEncode(value.toJson()));
  }

  // ══════════════════════════════════════════════════════════════════
  //  自建弹幕服务地址（T3 · dan-api 调研落地）
  // ══════════════════════════════════════════════════════════════════

  /// 存储键：自建弹幕服务基址
  ///
  /// # 为什么单独一个键（不复用弹弹play 那套）
  /// ```text
  /// 弹弹play 的凭证键（dsh.danmaku.appId / appSecret）语义是「给官方签名用」，
  /// 而这里是「换一个免凭证的后端地址」—— 两件事互不相干：
  /// 用户可能同时保留官方凭证、又临时切到自建服务。
  /// 混在一起 ⇒ 清其中一个会顺带清掉另一个。
  /// ```
  static const danmakuEndpointKey = 'dsh.danmaku.endpoint';

  /// 自建弹幕服务基址（空串 = 没配 ⇒ 走内置的官方/本机路径）
  static String get danmakuEndpoint => _data[danmakuEndpointKey] ?? '';

  /// 记住自建弹幕服务基址
  ///
  /// ⚠️ 传空串 = **清除键**（与 [setHomeSource] / [setLiveSourceGroups] 同一纪律：
  ///    不留垃圾键）。用户在设置里清空地址时必须能真的回到内置路径。
  static void setDanmakuEndpoint(String baseUrl) {
    if (baseUrl.trim().isEmpty) {
      remove(danmakuEndpointKey);
    } else {
      set(danmakuEndpointKey, baseUrl.trim());
    }
  }

  // ══════════════════════════════════════════════════════════════════
  //  弹幕代理（Owner 要 a+b：让用户在配置页选是否走代理）
  // ══════════════════════════════════════════════════════════════════

  /// 弹幕请求的代理模式：`direct` / `system` / `custom`
  ///
  /// # ★ 为什么不复用 `ProxyConfig`（按源存的那套）
  /// ```text
  /// `ProxyConfig` 的维度是 **provider**（`list_proxy_configs()` /
  /// `set_proxy_config(provider, config)`）—— 因为视频请求天然属于某个源。
  ///
  /// 而**弹幕请求不属于任何源**：一部番的弹幕可以来自内置公共实例，
  /// 与用户当前用哪个源看片**无关**。
  /// ⇒ 硬塞进 provider 维度会导致：
  ///     「同一部番换个源看，弹幕代理跟着变」—— 用户完全无法预期。
  /// ⇒ 所以单独两个全局键。
  /// ```
  static const danmakuProxyModeKey = 'dsh.danmaku.proxy.mode';
  static const danmakuProxyUrlKey = 'dsh.danmaku.proxy.url';

  /// 当前模式（未设置 ⇒ `direct`，即**默认不改变既有行为**）
  ///
  /// ⚠️ 默认必须是 direct：改前弹幕链路没有任何代理支持，
  ///    用户的既有使用方式不能被这次改动悄悄改掉。
  static String get danmakuProxyMode => _data[danmakuProxyModeKey] ?? 'direct';

  /// 自定义代理地址（仅 mode == 'custom' 时有意义；空串 = 没填）
  static String get danmakuProxyUrl => _data[danmakuProxyUrlKey] ?? '';

  /// 设定代理模式
  ///
  /// ⚠️ 传 `direct` = **清除模式键**（与 [setDanmakuEndpoint] 同一纪律：
  ///    不留垃圾键，且"默认值不落盘"便于日后改默认值）。
  ///    地址键只在 custom 时保留，其它模式一律清 —— 否则切回 direct 后
  ///    那个地址会一直躺在文件里，下次误切 custom 时**静默生效**。
  static void setDanmakuProxy({required String mode, String url = ''}) {
    if (mode == 'direct' || mode.isEmpty) {
      remove(danmakuProxyModeKey);
    } else {
      set(danmakuProxyModeKey, mode);
    }
    if (mode == 'custom' && url.trim().isNotEmpty) {
      set(danmakuProxyUrlKey, url.trim());
    } else {
      remove(danmakuProxyUrlKey);
    }
  }

  /// 存储键：布局骨架（Owner 第 14 条）
  ///
  /// # ★ 为什么放这里，**不**放进 ThemePack
  /// ```text
  /// 布局骨架 与 配色主题 是**正交**的两个维度：
  ///   配色 9 套（theme_pack.dart 管）    骨架 3 套（本键管）
  /// ⇒ 27 种组合。
  ///
  /// ⚠️ 若把骨架塞进 ThemePack，用户导入别人的配色主题时
  ///    **布局也会被一起改掉** —— 那不是他要的。
  ///    主题文件只该带「颜色」，不该带「控件摆在哪」。
  /// ```
  static const shellLayoutKey = 'shell.layout';

  /// 当前布局骨架 id（默认 `bottomBar` = 底栏式）
  ///
  /// ⚠️ 未知 id（老版本写入 / 手工改坏）⇒ 回落默认值，
  ///    不能让界面因为一个认不出的字符串就空白。
  static String get shellLayout => _data[shellLayoutKey] ?? 'bottomBar';

  /// 记住布局骨架（传空串 = 清除键，回到默认）
  static void setShellLayout(String layoutId) {
    if (layoutId.trim().isEmpty) {
      remove(shellLayoutKey);
    } else {
      set(shellLayoutKey, layoutId.trim());
    }
  }

  /// 存储键：自建弹幕服务的可选 token（放在路径前缀上，见 DanmakuEndpoint）
  static const danmakuTokenKey = 'dsh.danmaku.endpoint.token';

  /// 自建弹幕服务 token（空串 = 不带前缀）
  static String get danmakuToken => _data[danmakuTokenKey] ?? '';

  /// 记住 token（传空串 = 清除键）
  static void setDanmakuToken(String token) {
    if (token.trim().isEmpty) {
      remove(danmakuTokenKey);
    } else {
      set(danmakuTokenKey, token.trim());
    }
  }
}

/// 指向一个**具体直播频道**的引用（源 id + 频道 id）
///
/// # 为什么需要 `provider` 这一维
/// ```text
/// `LiveChannel.id` 只在**同一个源内**唯一：
///   实测本机两个直播源都有 id 形如 `1` / `2` 的频道
/// ⇒ 只存频道 id ⇒ 分组会命中**别的源**的同名频道（用户没选过的台）。
/// ⇒ 必须 (provider, channelId) 成对存。
/// ```
///
/// # 为什么不直接存 `LiveChannel` 对象
/// ```text
/// `LiveChannel` 还有 name / logo / group / now_playing —— 那些是**源给的
/// 实时数据**，会变（改名、换台标）。存进偏好里会立刻过期，
/// 而且用户换了源之后那份快照就成了假信息。
/// ⇒ 偏好只存**身份**（两个 id），名字等展示信息一律现取。
/// ```
///
/// ⚠️ 这个类**不依赖 Flutter**（本文件整体如此）⇒ 可直接单测。
class LiveChannelRef {
  const LiveChannelRef(this.provider, this.channelId);

  /// 源 id（`LiveGroup.provider`）
  final String provider;

  /// 频道 id（`LiveChannel.id`，**只在 [provider] 内唯一**）
  final String channelId;

  /// 序列化形态：`{"p": "...", "c": "..."}`
  ///
  /// ★ 用短键（p / c）而不是 provider / channelId：这个键会在用户的
  ///   ui-prefs.json 里出现很多次（一个组几十个频道），短键省一半体积。
  Map<String, String> toJson() => {'p': provider, 'c': channelId};

  /// 宽松解析：认不出来 ⇒ null（调用方**跳过这一项**，不让整份作废）
  static LiveChannelRef? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final p = raw['p'];
    final c = raw['c'];
    if (p is! String || p.isEmpty) return null;
    if (c is! String || c.isEmpty) return null;
    return LiveChannelRef(p, c);
  }

  /// 稳定字符串（用于去重 / 做 Widget key）
  String get key => '$provider\u0000$channelId';

  @override
  bool operator ==(Object other) =>
      other is LiveChannelRef &&
      other.provider == provider &&
      other.channelId == channelId;

  @override
  int get hashCode => Object.hash(provider, channelId);

  @override
  String toString() => '$provider/$channelId';
}

/// 直播自定义分组的平台/分类收录规则（可与具体频道 [LiveChannelRef] 混合使用）。
///
/// 语义：
/// - 仅指定 `platformId`/`platformName` ⇒ 收录该插件下整个平台的所有直播间；
/// - 同时指定 `categoryId`/`categoryName`（或仅指定分类）⇒ 收录对应分类下的直播间。
class LiveCatalogGroupRule {
  const LiveCatalogGroupRule({
    required this.provider,
    this.platformId,
    this.platformName,
    this.categoryId,
    this.categoryName,
  });

  final String provider;
  final String? platformId;
  final String? platformName;
  final String? categoryId;
  final String? categoryName;

  bool get hasPlatform =>
      (platformId != null && platformId!.trim().isNotEmpty) ||
      (platformName != null && platformName!.trim().isNotEmpty);

  bool get hasCategory =>
      (categoryId != null && categoryId!.trim().isNotEmpty) ||
      (categoryName != null && categoryName!.trim().isNotEmpty);

  bool get isPlatformRule => hasPlatform && !hasCategory;
  bool get isCategoryRule => hasCategory;

  String get displayLabel {
    final p = (platformName ?? platformId ?? '').trim();
    final c = (categoryName ?? categoryId ?? '').trim();
    if (p.isNotEmpty && c.isNotEmpty) return '$p / $c';
    if (p.isNotEmpty) return '平台 · $p';
    if (c.isNotEmpty) return '分类 · $c';
    return provider;
  }

  String get key =>
      '$provider\u0000${platformId ?? ''}\u0000${platformName ?? ''}\u0000${categoryId ?? ''}\u0000${categoryName ?? ''}';

  Map<String, String> toJson() => {
    'p': provider,
    if (platformId != null && platformId!.trim().isNotEmpty)
      'pid': platformId!.trim(),
    if (platformName != null && platformName!.trim().isNotEmpty)
      'pn': platformName!.trim(),
    if (categoryId != null && categoryId!.trim().isNotEmpty)
      'cid': categoryId!.trim(),
    if (categoryName != null && categoryName!.trim().isNotEmpty)
      'cn': categoryName!.trim(),
  };

  static LiveCatalogGroupRule? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final p = raw['p'];
    if (p is! String || p.trim().isEmpty) return null;
    String? readOpt(Object? v) =>
        v is String && v.trim().isNotEmpty ? v.trim() : null;
    final rule = LiveCatalogGroupRule(
      provider: p.trim(),
      platformId: readOpt(raw['pid']),
      platformName: readOpt(raw['pn']),
      categoryId: readOpt(raw['cid']),
      categoryName: readOpt(raw['cn']),
    );
    if (!rule.hasPlatform && !rule.hasCategory) return null;
    return rule;
  }

  /// 判断一个频道是否命中本规则
  bool matches({
    required String channelProvider,
    String? channelPlatformId,
    String? channelPlatformName,
    String? channelCategoryId,
    String? channelCategoryName,
    String? channelGroup,
    List<String> channelCategoryPath = const <String>[],
  }) {
    if (channelProvider != provider) return false;
    if (hasPlatform) {
      final pTargets = <String>{
        if (platformId != null && platformId!.trim().isNotEmpty)
          platformId!.trim().toLowerCase(),
        if (platformName != null && platformName!.trim().isNotEmpty)
          platformName!.trim().toLowerCase(),
      };
      final cPlatforms = <String>{
        if (channelPlatformId != null && channelPlatformId.trim().isNotEmpty)
          channelPlatformId.trim().toLowerCase(),
        if (channelPlatformName != null &&
            channelPlatformName.trim().isNotEmpty)
          channelPlatformName.trim().toLowerCase(),
      };
      if (pTargets.intersection(cPlatforms).isEmpty) return false;
    }
    if (hasCategory) {
      final cTargets = <String>{
        if (categoryId != null && categoryId!.trim().isNotEmpty)
          categoryId!.trim().toLowerCase(),
        if (categoryName != null && categoryName!.trim().isNotEmpty)
          categoryName!.trim().toLowerCase(),
      };
      final cActual = <String>{
        if (channelCategoryId != null && channelCategoryId.trim().isNotEmpty)
          channelCategoryId.trim().toLowerCase(),
        if (channelCategoryName != null &&
            channelCategoryName.trim().isNotEmpty)
          channelCategoryName.trim().toLowerCase(),
        if (channelGroup != null && channelGroup.trim().isNotEmpty)
          channelGroup.trim().toLowerCase(),
        for (final seg in channelCategoryPath)
          if (seg.trim().isNotEmpty) seg.trim().toLowerCase(),
      };
      if (cTargets.intersection(cActual).isEmpty) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      other is LiveCatalogGroupRule && other.key == key;

  @override
  int get hashCode => key.hashCode;

  @override
  String toString() => 'LiveCatalogGroupRule($provider: $displayLabel)';
}

class LiveLastWatched {
  const LiveLastWatched({
    required this.provider,
    required this.channelId,
    this.groupFilter,
    this.sourceFilter,
    this.sourceGroupFilter,
  });

  final String provider;
  final String channelId;
  final String? groupFilter;
  final String? sourceFilter;
  final String? sourceGroupFilter;

  LiveChannelRef get ref => LiveChannelRef(provider, channelId);

  Map<String, String> toJson() => {
    'p': provider,
    'c': channelId,
    if (groupFilter != null && groupFilter!.isNotEmpty) 'g': groupFilter!,
    if (sourceFilter != null && sourceFilter!.isNotEmpty) 's': sourceFilter!,
    if (sourceGroupFilter != null && sourceGroupFilter!.isNotEmpty)
      'sg': sourceGroupFilter!,
  };

  static LiveLastWatched? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final p = raw['p'];
    final c = raw['c'];
    if (p is! String || p.isEmpty) return null;
    if (c is! String || c.isEmpty) return null;
    String? readOpt(Object? v) => v is String && v.isNotEmpty ? v : null;
    return LiveLastWatched(
      provider: p,
      channelId: c,
      groupFilter: readOpt(raw['g']),
      sourceFilter: readOpt(raw['s']),
      sourceGroupFilter: readOpt(raw['sg']),
    );
  }

  LiveLastWatched copyWith({
    String? provider,
    String? channelId,
    String? groupFilter,
    bool clearGroupFilter = false,
    String? sourceFilter,
    bool clearSourceFilter = false,
    String? sourceGroupFilter,
    bool clearSourceGroupFilter = false,
  }) => LiveLastWatched(
    provider: provider ?? this.provider,
    channelId: channelId ?? this.channelId,
    groupFilter: clearGroupFilter ? null : (groupFilter ?? this.groupFilter),
    sourceFilter:
        clearSourceFilter ? null : (sourceFilter ?? this.sourceFilter),
    sourceGroupFilter: clearSourceGroupFilter
        ? null
        : (sourceGroupFilter ?? this.sourceGroupFilter),
  );

  @override
  bool operator ==(Object other) =>
      other is LiveLastWatched &&
      other.provider == provider &&
      other.channelId == channelId &&
      other.groupFilter == groupFilter &&
      other.sourceFilter == sourceFilter &&
      other.sourceGroupFilter == sourceGroupFilter;

  @override
  int get hashCode => Object.hash(
    provider,
    channelId,
    groupFilter,
    sourceFilter,
    sourceGroupFilter,
  );

  @override
  String toString() =>
      'LiveLastWatched($provider/$channelId, group=$groupFilter, source=$sourceFilter, sourceGroup=$sourceGroupFilter)';
}

/// 轻量日志（这个文件不依赖 Flutter，所以用 print）
void debugLog(String msg) {
  // ignore: avoid_print
  print('[UI-PREFS] $msg');
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueNotifier, debugPrint, kIsWeb;

import 'ffi.dart' show userErrorText;
import 'sourin_api.dart';
import 'ui_prefs.dart';

/// 本地开发目录热重载状态快照。
class LocalPluginHotReloadState {
  const LocalPluginHotReloadState({
    this.watchDirectory = '',
    this.enabled = false,
    this.syncDeletes = true,
    this.syncing = false,
    this.lastResult,
    this.lastSyncAt,
    this.lastError,
    this.changeCount = 0,
  });

  final String watchDirectory;
  final bool enabled;
  final bool syncDeletes;
  final bool syncing;
  final LocalPluginBatchResult? lastResult;
  final DateTime? lastSyncAt;
  final String? lastError;
  final int changeCount;

  bool get isActive => enabled && watchDirectory.trim().isNotEmpty;

  LocalPluginHotReloadState copyWith({
    String? watchDirectory,
    bool? enabled,
    bool? syncDeletes,
    bool? syncing,
    LocalPluginBatchResult? lastResult,
    bool clearLastResult = false,
    DateTime? lastSyncAt,
    bool clearLastSyncAt = false,
    String? lastError,
    bool clearLastError = false,
    int? changeCount,
  }) => LocalPluginHotReloadState(
    watchDirectory: watchDirectory ?? this.watchDirectory,
    enabled: enabled ?? this.enabled,
    syncDeletes: syncDeletes ?? this.syncDeletes,
    syncing: syncing ?? this.syncing,
    lastResult: clearLastResult ? null : (lastResult ?? this.lastResult),
    lastSyncAt: clearLastSyncAt ? null : (lastSyncAt ?? this.lastSyncAt),
    lastError: clearLastError ? null : (lastError ?? this.lastError),
    changeCount: changeCount ?? this.changeCount,
  );
}

typedef LocalPluginDirectorySyncer =
    Future<LocalPluginBatchResult> Function(
      String directory, {
      required bool devWatch,
      required bool syncDeletes,
    });

/// 外部本地 JS 插件开发目录热重载监听器（单例，桌面端可用）。
///
/// 职责：
/// - 持久化开发目录路径、监听开关与同步删除开关到 `UiPrefs`；
/// - 递归监听本地目录的 `.js` 文件创建/修改/移动/删除事件，做 350ms 防抖合并；
/// - 串行调用 Rust `sync_local_plugin_directory(devWatch: true, syncDeletes: ...)`，
///   在有同步中并发到达的新变更时排入一次尾随同步，确保绝不漏刷且不竞态；
/// - 仅在真正发生插件新增/更新/删除时通知应用刷新首页、搜索与源管理页。
class LocalPluginHotReloadService {
  LocalPluginHotReloadService._();

  static final LocalPluginHotReloadService instance =
      LocalPluginHotReloadService._();

  static const prefWatchDirectoryKey = 'sourin.localPluginDev.watchDir';
  static const prefEnabledKey = 'sourin.localPluginDev.enabled';
  static const prefSyncDeletesKey = 'sourin.localPluginDev.syncDeletes';

  static const Set<String> _ignoredDirNames = {
    'node_modules',
    'target',
    'build',
    'dist',
    '__pycache__',
    '.git',
    '.meta',
    '.versions',
    '.data',
    '.workspace',
  };

  final ValueNotifier<LocalPluginHotReloadState> state = ValueNotifier(
    const LocalPluginHotReloadState(),
  );

  /// 每次热重载导致插件集合发生实际变化时递增，供 UI（如 Shell / SourceManagerPage）订阅刷新。
  final ValueNotifier<int> reloadRevision = ValueNotifier<int>(0);

  StreamSubscription<FileSystemEvent>? _watcherSub;
  Timer? _debounceTimer;
  Timer? _fallbackPollTimer;
  bool _pendingSync = false;
  int _generation = 0;

  /// 测试可注入自定义同步器、监听流与防抖时长。
  LocalPluginDirectorySyncer? debugSyncOverride;
  Stream<FileSystemEvent> Function(Directory dir)? debugWatchOverride;
  Duration debounceDuration = const Duration(milliseconds: 350);
  Duration fallbackPollInterval = const Duration(seconds: 2);

  static bool get isSupportedPlatform {
    if (kIsWeb) return false;
    return Platform.isMacOS || Platform.isWindows || Platform.isLinux;
  }

  static bool _readBoolPref(String key, {required bool fallback}) {
    final raw = UiPrefs.get(key)?.trim().toLowerCase();
    if (raw == '1' || raw == 'true') return true;
    if (raw == '0' || raw == 'false') return false;
    return fallback;
  }

  static void _writeBoolPref(String key, bool value) {
    UiPrefs.set(key, value ? '1' : '0');
  }

  /// 应用启动后从 `UiPrefs` 恢复监听配置（若开启则自动连接目录监听并同步一次）。
  Future<void> restoreFromPrefs({bool triggerInitialSync = true}) async {
    if (!isSupportedPlatform) return;
    final dir = UiPrefs.get(prefWatchDirectoryKey)?.trim() ?? '';
    final enabled = _readBoolPref(prefEnabledKey, fallback: false);
    final syncDeletes = _readBoolPref(prefSyncDeletesKey, fallback: true);
    state.value = state.value.copyWith(
      watchDirectory: dir,
      enabled: enabled && dir.isNotEmpty,
      syncDeletes: syncDeletes,
      clearLastError: true,
    );
    if (enabled && dir.isNotEmpty) {
      await _startWatcher(dir, triggerInitialSync: triggerInitialSync);
    }
  }

  /// 绑定本地开发目录并立即开启热重载监听，返回首次同步结果。
  Future<LocalPluginBatchResult?> startWatching(
    String directory, {
    bool syncDeletes = true,
  }) async {
    final trimmed = directory.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('请选择有效的本地开发目录');
    }
    UiPrefs.set(prefWatchDirectoryKey, trimmed);
    _writeBoolPref(prefEnabledKey, true);
    _writeBoolPref(prefSyncDeletesKey, syncDeletes);
    state.value = state.value.copyWith(
      watchDirectory: trimmed,
      enabled: true,
      syncDeletes: syncDeletes,
      clearLastError: true,
    );
    return _startWatcher(trimmed, triggerInitialSync: true);
  }

  /// 停止监听（保留上次目录路径，便于下次一键恢复；不删除已安装插件）。
  Future<void> stopWatching({bool clearDirectory = false}) async {
    _generation++;
    _writeBoolPref(prefEnabledKey, false);
    if (clearDirectory) {
      UiPrefs.remove(prefWatchDirectoryKey);
    }
    state.value = state.value.copyWith(
      watchDirectory: clearDirectory ? '' : state.value.watchDirectory,
      enabled: false,
      syncing: false,
      clearLastError: true,
    );
    await _cancelWatchResources();
  }

  /// 切换开发阶段是否同步删除已从开发目录移除的插件。
  Future<void> setSyncDeletes(bool value) async {
    _writeBoolPref(prefSyncDeletesKey, value);
    state.value = state.value.copyWith(syncDeletes: value);
    if (state.value.isActive) {
      await syncNow(reason: 'toggle-sync-deletes');
    }
  }

  /// 手动立即触发一次目录同步。
  Future<LocalPluginBatchResult?> syncNow({String reason = 'manual'}) async {
    final current = state.value;
    final dir = current.watchDirectory.trim();
    if (dir.isEmpty) return null;
    if (current.syncing) {
      _pendingSync = true;
      return null;
    }
    final generation = _generation;
    state.value = current.copyWith(syncing: true, clearLastError: true);
    LocalPluginBatchResult? result;
    try {
      final syncer =
          debugSyncOverride ??
          (String path, {required bool devWatch, required bool syncDeletes}) =>
              SourinApi.syncLocalPluginDirectory(
                path,
                devWatch: devWatch,
                syncDeletes: syncDeletes,
              );
      result = await syncer(
        dir,
        devWatch: true,
        syncDeletes: state.value.syncDeletes,
      );
      if (generation != _generation) return null;
      final now = DateTime.now();
      final nextCount =
          state.value.changeCount + (result.changed ? 1 : 0);
      state.value = state.value.copyWith(
        syncing: false,
        lastResult: result,
        lastSyncAt: now,
        clearLastError: true,
        changeCount: nextCount,
      );
      if (result.changed) {
        reloadRevision.value++;
        debugPrint(
          '[LOCAL-DEV] 热重载($reason): ${result.summaryText}',
        );
      }
    } catch (e) {
      if (generation != _generation) return null;
      state.value = state.value.copyWith(
        syncing: false,
        lastError: userErrorText(e),
      );
      debugPrint('[LOCAL-DEV] 热重载失败($reason): $e');
    }

    if (_pendingSync && generation == _generation && state.value.isActive) {
      _pendingSync = false;
      return syncNow(reason: 'trailing');
    }
    return result;
  }

  Future<LocalPluginBatchResult?> _startWatcher(
    String directory, {
    required bool triggerInitialSync,
  }) async {
    final generation = ++_generation;
    await _cancelWatchResources();
    final dir = Directory(directory);
    if (!await dir.exists()) {
      if (generation == _generation) {
        state.value = state.value.copyWith(
          enabled: false,
          syncing: false,
          lastError: '本地开发目录不存在或无法访问',
        );
        _writeBoolPref(prefEnabledKey, false);
      }
      return null;
    }

    final watchRoots = <String>[directory];
    try {
      final resolved = dir.resolveSymbolicLinksSync();
      if (resolved.isNotEmpty && resolved != directory) {
        watchRoots.add(resolved);
      }
    } catch (_) {}

    try {
      final stream = debugWatchOverride != null
          ? debugWatchOverride!(dir)
          : dir.watch(recursive: true);
      _watcherSub = stream.listen(
        (event) {
          if (generation != _generation || !state.value.isActive) return;
          if (!_shouldTriggerForEvent(watchRoots, event)) return;
          _scheduleDebouncedSync();
        },
        onError: (Object err) {
          if (generation != _generation) return;
          debugPrint('[LOCAL-DEV] 目录监听异常，切回定时巡检: $err');
          _ensureFallbackPoll(generation);
        },
      );
    } catch (e) {
      debugPrint('[LOCAL-DEV] 当前平台不支持递归目录事件，启用定时巡检: $e');
      _ensureFallbackPoll(generation);
    }

    if (triggerInitialSync) {
      return syncNow(reason: 'initial');
    }
    return null;
  }

  void _ensureFallbackPoll(int generation) {
    _fallbackPollTimer?.cancel();
    _fallbackPollTimer = Timer.periodic(fallbackPollInterval, (_) {
      if (generation != _generation || !state.value.isActive) {
        _fallbackPollTimer?.cancel();
        return;
      }
      unawaited(syncNow(reason: 'poll'));
    });
  }

  void _scheduleDebouncedSync() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounceDuration, () {
      if (!state.value.isActive) return;
      unawaited(syncNow(reason: 'fs-event'));
    });
  }

  bool _shouldTriggerForEvent(List<String> roots, FileSystemEvent event) {
    final candidates = <String>[
      event.path,
      if (event is FileSystemMoveEvent && event.destination != null)
        event.destination!,
    ];
    final isDeleteOrMove =
        event is FileSystemDeleteEvent || event is FileSystemMoveEvent;
    for (final rawPath in candidates) {
      if (_shouldTriggerForPath(roots, rawPath, isDeleteOrMove: isDeleteOrMove)) {
        return true;
      }
    }
    return false;
  }

  bool _shouldTriggerForPath(
    List<String> roots,
    String rawPath, {
    required bool isDeleteOrMove,
  }) {
    final rel = _relativePath(roots, rawPath);
    final segments = rel
        .split(RegExp(r'[/\\]+'))
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    if (segments.any(
      (seg) =>
          seg.startsWith('.') ||
          _ignoredDirNames.contains(seg.toLowerCase()),
    )) {
      return false;
    }
    if (rawPath.toLowerCase().endsWith('.js')) {
      return true;
    }
    return isDeleteOrMove;
  }

  String _relativePath(List<String> roots, String fullPath) {
    final normFull = fullPath.replaceAll('\\', '/');
    final lowerFull = normFull.toLowerCase();
    for (final root in roots) {
      final normRoot = root.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');
      if (normRoot.isEmpty) continue;
      if (normFull == normRoot) return '';
      if (normFull.startsWith('$normRoot/')) {
        return normFull.substring(normRoot.length + 1);
      }
      final lowerRoot = normRoot.toLowerCase();
      if (lowerFull == lowerRoot) return '';
      if (lowerFull.startsWith('$lowerRoot/')) {
        return normFull.substring(normRoot.length + 1);
      }
    }
    return normFull;
  }

  Future<void> _cancelWatchResources() async {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _fallbackPollTimer?.cancel();
    _fallbackPollTimer = null;
    _pendingSync = false;
    final sub = _watcherSub;
    _watcherSub = null;
    if (sub != null) {
      await sub.cancel();
    }
  }

  /// 测试重置专用：释放监听器并清空内存状态。
  Future<void> debugResetForTest() async {
    _generation++;
    await _cancelWatchResources();
    debugSyncOverride = null;
    debugWatchOverride = null;
    debounceDuration = const Duration(milliseconds: 350);
    fallbackPollInterval = const Duration(seconds: 2);
    state.value = const LocalPluginHotReloadState();
    reloadRevision.value = 0;
  }

  /// 测试专用：向当前监听目录注入一条模拟路径变更事件，验证忽略规则与防抖合并。
  bool debugNotifyPathForTest(
    String path, {
    bool isDelete = false,
  }) {
    if (!state.value.isActive) return false;
    final dir = Directory(state.value.watchDirectory);
    final watchRoots = <String>[state.value.watchDirectory];
    try {
      final resolved = dir.resolveSymbolicLinksSync();
      if (resolved.isNotEmpty && resolved != state.value.watchDirectory) {
        watchRoots.add(resolved);
      }
    } catch (_) {}
    if (!_shouldTriggerForPath(watchRoots, path, isDeleteOrMove: isDelete)) {
      return false;
    }
    _scheduleDebouncedSync();
    return true;
  }
}

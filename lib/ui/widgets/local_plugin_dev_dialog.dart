import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/ffi.dart' show userErrorText;
import '../../core/local_plugin_hot_reload.dart';
import '../../core/sourin_api.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import 'app_dialog_shell.dart';
import 'app_toast.dart';
import 'miuix_controls.dart' as ui;
import 'overlay_motion.dart';

const XTypeGroup _kJsPluginFileGroup = XTypeGroup(
  label: 'JS 插件 (.js)',
  extensions: <String>['js'],
  uniformTypeIdentifiers: <String>[
    'com.netscape.javascript-source',
    'public.source-code',
    'public.plain-text',
  ],
);

typedef LocalJsFilesPicker = Future<List<XFile>> Function();
typedef LocalJsDirectoryPicker = Future<String?> Function();

/// 弹出「本地 JS 安装与开发热重载」管理弹窗。
/// 返回 `true` 表示本次交互期间发生过插件安装/更新/删除。
Future<bool> showLocalPluginDevDialog(
  BuildContext context, {
  VoidCallback? onSourcesChanged,
  LocalJsFilesPicker? pickFilesOverride,
  LocalJsDirectoryPicker? pickDirectoryOverride,
}) async {
  final changed = await showAppDialog<bool>(
    context: context,
    builder: (_) => LocalPluginDevDialog(
      onSourcesChanged: onSourcesChanged,
      pickFilesOverride: pickFilesOverride,
      pickDirectoryOverride: pickDirectoryOverride,
    ),
  );
  return changed == true;
}

class LocalPluginDevDialog extends StatefulWidget {
  const LocalPluginDevDialog({
    super.key,
    this.onSourcesChanged,
    this.pickFilesOverride,
    this.pickDirectoryOverride,
  });

  final VoidCallback? onSourcesChanged;
  final LocalJsFilesPicker? pickFilesOverride;
  final LocalJsDirectoryPicker? pickDirectoryOverride;

  @override
  State<LocalPluginDevDialog> createState() => _LocalPluginDevDialogState();
}

class _LocalPluginDevDialogState extends State<LocalPluginDevDialog> {
  final _service = LocalPluginHotReloadService.instance;
  bool _busy = false;
  bool _mutated = false;
  LocalPluginBatchResult? _lastBatchResult;
  String? _lastActionTitle;
  String? _errorText;

  Future<void> _installLocalFiles() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _errorText = null;
    });
    try {
      final files = widget.pickFilesOverride != null
          ? await widget.pickFilesOverride!()
          : await openFiles(
              acceptedTypeGroups: const <XTypeGroup>[_kJsPluginFileGroup],
              confirmButtonText: '安装所选 JS',
            );
      if (files.isEmpty || !mounted) return;

      final paths = <String>[];
      final entries = <LocalPluginSourceEntry>[];
      var allReadablePaths = true;
      for (final file in files) {
        final p = file.path.trim();
        if (p.isNotEmpty && File(p).existsSync()) {
          paths.add(p);
        } else {
          allReadablePaths = false;
          break;
        }
      }
      if (!allReadablePaths) {
        for (final file in files) {
          final bytes = await file.readAsBytes();
          entries.add(
            LocalPluginSourceEntry(
              name: file.name,
              source: utf8.decode(bytes, allowMalformed: true),
            ),
          );
        }
      }

      final result = await SourinApi.installLocalPluginFiles(
        paths: allReadablePaths ? paths : const [],
        entries: allReadablePaths ? const [] : entries,
      );
      if (!mounted) return;
      setState(() {
        _lastBatchResult = result;
        _lastActionTitle = '本地文件安装（已选 ${files.length} 个）';
        if (result.changed) _mutated = true;
      });
      if (result.changed) {
        widget.onSourcesChanged?.call();
      }
      showAppToast(context, '本地 JS 导入：${result.summaryText}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorText = userErrorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importDirectoryOnce() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _errorText = null;
    });
    try {
      final dir = widget.pickDirectoryOverride != null
          ? await widget.pickDirectoryOverride!()
          : await getDirectoryPath(confirmButtonText: '递归导入此目录');
      if (dir == null || dir.trim().isEmpty || !mounted) return;
      final result = await SourinApi.syncLocalPluginDirectory(
        dir,
        devWatch: false,
        syncDeletes: false,
      );
      if (!mounted) return;
      setState(() {
        _lastBatchResult = result;
        _lastActionTitle = '目录递归导入';
        if (result.changed) _mutated = true;
      });
      if (result.changed) {
        widget.onSourcesChanged?.call();
      }
      showAppToast(context, '目录递归导入：${result.summaryText}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorText = userErrorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickAndStartWatch() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _errorText = null;
    });
    try {
      final dir = widget.pickDirectoryOverride != null
          ? await widget.pickDirectoryOverride!()
          : await getDirectoryPath(confirmButtonText: '监听此开发目录');
      if (dir == null || dir.trim().isEmpty || !mounted) return;
      final result = await _service.startWatching(
        dir,
        syncDeletes: _service.state.value.syncDeletes,
      );
      if (!mounted) return;
      if (result != null) {
        setState(() {
          _lastBatchResult = result;
          _lastActionTitle = '开发目录首次同步';
          if (result.changed) _mutated = true;
        });
        if (result.changed) {
          widget.onSourcesChanged?.call();
        }
        showAppToast(context, '已开启热重载：${result.summaryText}');
      } else if (_service.state.value.lastError != null) {
        setState(() => _errorText = _service.state.value.lastError);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorText = userErrorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _resumeWatch() async {
    final dir = _service.state.value.watchDirectory.trim();
    if (_busy || dir.isEmpty) return;
    setState(() {
      _busy = true;
      _errorText = null;
    });
    try {
      final result = await _service.startWatching(
        dir,
        syncDeletes: _service.state.value.syncDeletes,
      );
      if (!mounted) return;
      if (result != null) {
        setState(() {
          _lastBatchResult = result;
          _lastActionTitle = '恢复热重载同步';
          if (result.changed) _mutated = true;
        });
        if (result.changed) {
          widget.onSourcesChanged?.call();
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorText = userErrorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _manualSyncWatch() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _errorText = null;
    });
    try {
      final result = await _service.syncNow(reason: 'dialog-manual');
      if (!mounted) return;
      if (result != null) {
        setState(() {
          _lastBatchResult = result;
          _lastActionTitle = '手动同步开发目录';
          if (result.changed) _mutated = true;
        });
        if (result.changed) {
          widget.onSourcesChanged?.call();
        }
        showAppToast(context, '同步完成：${result.summaryText}');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorText = userErrorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stopWatch() async {
    if (_busy) return;
    await _service.stopWatching();
    if (!mounted) return;
    showAppToast(context, '已停止本地开发热重载监听');
  }

  String _formatTime(DateTime? dt) {
    if (dt == null) return '尚未同步';
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    final s = dt.second.toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final desktopWatchSupported = LocalPluginHotReloadService.isSupportedPlatform;

    return AppDialogShell(
      title: '本地 JS 插件与开发热重载',
      subtitle: '支持选择单个/多个 .js 文件或递归导入目录；按「@author + @name」区分归属防误覆盖',
      width: 660,
      onClose: () => Navigator.of(context).pop(_mutated),
      actions: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ui.FilledButton(
            onPressed: () => Navigator.of(context).pop(_mutated),
            child: const Text('完成'),
          ),
        ],
      ),
      child: ValueListenableBuilder<LocalPluginHotReloadState>(
        valueListenable: _service.state,
        builder: (context, watchState, _) {
          final effectiveResult = _lastBatchResult ?? watchState.lastResult;
          final effectiveError = _errorText ?? watchState.lastError;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              _sectionCard(
                colors,
                title: '一次性导入本地 JS 插件',
                subtitle: '选择 1 个或多个 .js 文件，或选择目录递归扫描全部子目录中的 .js（跳过隐藏目录与构建产物）',
                child: Wrap(
                  spacing: Sp.x2,
                  runSpacing: Sp.x2,
                  children: [
                    ui.FilledButton.icon(
                      key: const ValueKey('local-js-pick-files'),
                      onPressed: _busy ? null : _installLocalFiles,
                      icon: const Icon(AppIcons.code, size: 16),
                      label: const Text('选择 JS 文件（可多选）'),
                    ),
                    if (desktopWatchSupported)
                      ui.OutlinedButton.icon(
                        key: const ValueKey('local-js-pick-directory'),
                        onPressed: _busy ? null : _importDirectoryOnce,
                        icon: const Icon(AppIcons.folder_open_outlined, size: 16),
                        label: const Text('选择目录递归导入'),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: Sp.x3),
              _sectionCard(
                colors,
                title: '本地开发热重载（监听目录）',
                subtitle: desktopWatchSupported
                    ? '递归监听外部开发目录：保存 `.js` 自动增量校验并热重载；仅对当前目录纳管且「作者 + 名称」一致的插件生效'
                    : '目录实时监听仅在桌面端（macOS / Windows / Linux）可用',
                trailing: watchState.isActive
                    ? Container(
                        key: const ValueKey('local-js-watch-active-badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: colors.primaryContainer,
                          borderRadius: BorderRadius.circular(Radii.xs),
                        ),
                        child: Text(
                          watchState.syncing ? '同步中…' : '监听中',
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            color: colors.onPrimaryContainer,
                            fontWeight: FontWeights.semibold,
                          ),
                        ),
                      )
                    : null,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (watchState.watchDirectory.isNotEmpty) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Sp.x2,
                          vertical: Sp.x2,
                        ),
                        decoration: BoxDecoration(
                          color: colors.surfaceContainerHighest.withValues(
                            alpha: 0.45,
                          ),
                          borderRadius: BorderRadius.circular(Radii.xs),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              AppIcons.folder_open_outlined,
                              size: 16,
                              color: colors.onSurfaceVariant,
                            ),
                            const SizedBox(width: Sp.x2),
                            Expanded(
                              child: Text(
                                watchState.watchDirectory,
                                key: const ValueKey('local-js-watch-dir-text'),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: FontSizes.cap,
                                  color: colors.onSurface,
                                ),
                              ),
                            ),
                            const SizedBox(width: Sp.x2),
                            Text(
                              '上次同步 ${_formatTime(watchState.lastSyncAt)}',
                              style: TextStyle(
                                fontSize: FontSizes.cap,
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: Sp.x2),
                    ],
                    if (desktopWatchSupported) ...[
                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  '删除文件时同步卸载对应插件',
                                  style: TextStyle(fontSize: FontSizes.base),
                                ),
                                Text(
                                  '仅影响由当前开发目录纳管且「@author + @name」匹配的插件，不会误删扩展市场或其它来源插件',
                                  style: TextStyle(
                                    fontSize: FontSizes.cap,
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: Sp.x2),
                          ui.Switch(
                            key: const ValueKey('local-js-watch-sync-deletes'),
                            value: watchState.syncDeletes,
                            onChanged: _busy
                                ? null
                                : (value) =>
                                      unawaited(_service.setSyncDeletes(value)),
                          ),
                        ],
                      ),
                      const SizedBox(height: Sp.x2),
                      Wrap(
                        spacing: Sp.x2,
                        runSpacing: Sp.x2,
                        children: [
                          ui.FilledButton.icon(
                            key: const ValueKey('local-js-watch-pick-dir'),
                            onPressed: _busy ? null : _pickAndStartWatch,
                            icon: const Icon(
                              AppIcons.folder_open_outlined,
                              size: 16,
                            ),
                            label: Text(
                              watchState.watchDirectory.isEmpty
                                  ? '选择目录并开启热重载'
                                  : '更换监听目录',
                            ),
                          ),
                          if (watchState.isActive) ...[
                            ui.OutlinedButton.icon(
                              key: const ValueKey('local-js-watch-sync-now'),
                              onPressed: (_busy || watchState.syncing)
                                  ? null
                                  : _manualSyncWatch,
                              icon: const Icon(AppIcons.refresh, size: 16),
                              label: const Text('立即同步'),
                            ),
                            ui.OutlinedButton(
                              key: const ValueKey('local-js-watch-stop'),
                              onPressed: _busy ? null : _stopWatch,
                              child: const Text('停止监听'),
                            ),
                          ] else if (watchState.watchDirectory.isNotEmpty) ...[
                            ui.OutlinedButton(
                              key: const ValueKey('local-js-watch-resume'),
                              onPressed: _busy ? null : _resumeWatch,
                              child: const Text('恢复监听'),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              if (effectiveError != null && effectiveError.isNotEmpty) ...[
                const SizedBox(height: Sp.x3),
                Container(
                  padding: const EdgeInsets.all(Sp.x2),
                  decoration: BoxDecoration(
                    color: colors.errorContainer.withValues(alpha: 0.65),
                    borderRadius: BorderRadius.circular(Radii.xs),
                  ),
                  child: Text(
                    effectiveError,
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: colors.onErrorContainer,
                    ),
                  ),
                ),
              ],
              if (effectiveResult != null) ...[
                const SizedBox(height: Sp.x3),
                _resultSection(colors, effectiveResult),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _sectionCard(
    ColorScheme colors, {
    required String title,
    required String subtitle,
    required Widget child,
    Widget? trailing,
  }) => Container(
    padding: const EdgeInsets.all(Sp.x3),
    decoration: BoxDecoration(
      color: colors.surfaceContainerLow.withValues(alpha: 0.72),
      borderRadius: BorderRadius.circular(Radii.sm),
      border: Border.all(
        color: colors.outlineVariant.withValues(alpha: 0.72),
      ),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                  fontSize: FontSizes.base,
                  fontWeight: FontWeights.semibold,
                ),
              ),
            ),
            if (trailing != null) trailing,
          ],
        ),
        const SizedBox(height: 4),
        Text(
          subtitle,
          style: TextStyle(
            fontSize: FontSizes.cap,
            color: colors.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Sp.x2),
        child,
      ],
    ),
  );

  Widget _resultSection(ColorScheme colors, LocalPluginBatchResult result) =>
      Container(
        key: const ValueKey('local-js-batch-result'),
        padding: const EdgeInsets.all(Sp.x3),
        decoration: BoxDecoration(
          color: colors.surfaceContainerLowest,
          borderRadius: BorderRadius.circular(Radii.sm),
          border: Border.all(
            color: colors.outlineVariant.withValues(alpha: 0.72),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${_lastActionTitle ?? '最近一次同步'}：${result.summaryText}',
              style: const TextStyle(
                fontSize: FontSizes.base,
                fontWeight: FontWeights.semibold,
              ),
            ),
            if (result.conflicts.isNotEmpty) ...[
              const SizedBox(height: Sp.x2),
              Text(
                '归属冲突（已跳过）：',
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  fontWeight: FontWeights.semibold,
                  color: colors.tertiary,
                ),
              ),
              const SizedBox(height: 4),
              for (final c in result.conflicts.take(6))
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(
                    '· ${c.sourcePath}（@${c.id}）：${c.reason}',
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
            if (result.failed.isNotEmpty) ...[
              const SizedBox(height: Sp.x2),
              Text(
                '失败明细：',
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  fontWeight: FontWeights.semibold,
                  color: colors.error,
                ),
              ),
              const SizedBox(height: 4),
              for (final f in result.failed.take(6))
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(
                    '· ${f.sourcePath}：${f.reason}',
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: colors.error,
                    ),
                  ),
                ),
            ],
          ],
        ),
      );
}

// Separate, persistent link and local JS fields. Selection alone determines
// which input becomes the running plugin after Save.
library;

import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'miuix_controls.dart' as ui;

import 'package:material_ui/material_ui.dart';

import '../../core/sourin_api.dart';
import '../../core/ffi.dart' show userErrorText;
import '../tokens.dart';
import 'app_dialog_shell.dart';
import 'overlay_motion.dart';
import 'source_address_fields.dart';
import '../../design/icons/app_icons.dart';

enum PluginInputKind { link, source }

class PluginEditResult {
  const PluginEditResult({
    required this.kind,
    required this.link,
    required this.source,
  });

  final PluginInputKind kind;
  final String link;
  final String source;
  String get text => kind == PluginInputKind.link ? link : source;
}

Future<PluginEditResult?> showPluginEditDialog({
  required BuildContext context,
  PluginEntry? existing,
  VoidCallback? onOpenLocalDev,
  Future<XFile?> Function()? pickSingleFileOverride,
}) {
  return showAppDialog<PluginEditResult>(
    context: context,
    builder: (_) => PluginEditDialogBody(
      existing: existing,
      onOpenLocalDev: onOpenLocalDev,
      pickSingleFileOverride: pickSingleFileOverride,
    ),
  );
}

// Kept for legacy regression probes. Actual migration now lives in the core editor.
PluginInputKind kindForExisting({String? sourceUrl}) {
  final url = sourceUrl?.trim() ?? '';
  return url.isEmpty ? PluginInputKind.source : PluginInputKind.link;
}

class PluginEditDialogBody extends StatefulWidget {
  const PluginEditDialogBody({
    super.key,
    this.existing,
    this.onOpenLocalDev,
    this.pickSingleFileOverride,
  });

  final PluginEntry? existing;
  final VoidCallback? onOpenLocalDev;
  final Future<XFile?> Function()? pickSingleFileOverride;

  @override
  State<PluginEditDialogBody> createState() => _PluginEditDialogState();
}

class _PluginEditDialogState extends State<PluginEditDialogBody> {
  final _sourceController = TextEditingController();
  final _linkController = TextEditingController();
  final _sourceFocus = FocusNode();
  final _linkFocus = FocusNode();
  PluginInputKind _kind = PluginInputKind.source;
  String _initialSource = '';
  String _initialLink = '';
  PluginInputKind _initialKind = PluginInputKind.source;
  bool _confirmingClose = false;

  TextEditingController get _ctl =>
      _kind == PluginInputKind.link ? _linkController : _sourceController;

  bool get _dirty =>
      _sourceController.text != _initialSource ||
      _linkController.text != _initialLink ||
      _kind != _initialKind;

  Future<void> _requestClose() async {
    if (_confirmingClose) return;
    _confirmingClose = true;
    final discard = !_dirty || await confirmSourceDraftDiscard(context);
    _confirmingClose = false;
    if (discard && mounted) Navigator.of(context).pop();
  }

  bool get _isEdit => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    if (e != null) {
      _loadSourceAndSource(e.file, e.id);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _sourceFocus.requestFocus();
      });
    }
  }

  bool _loadingSource = false;
  String? _loadError;
  Future<void> _loadSourceAndSource(String file, String id) async {
    setState(() => _loadingSource = true);
    try {
      final config = await SourinApi.readPluginEditor(file, id);
      if (!mounted) return;
      setState(() {
        _sourceController.text = config.source;
        _linkController.text = config.link;
        _initialSource = config.source;
        _initialLink = config.link;
        _kind = config.useLink ? PluginInputKind.link : PluginInputKind.source;
        _initialKind = _kind;
        _loadingSource = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          (_kind == PluginInputKind.link ? _linkFocus : _sourceFocus)
              .requestFocus();
        }
      });
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _loadError = userErrorText(err);
        _loadingSource = false;
      });
      return;
    }
  }

  @override
  void dispose() {
    _sourceController.dispose();
    _linkController.dispose();
    _sourceFocus.dispose();
    _linkFocus.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    setState(() {});
  }

  static const XTypeGroup _kJsFileGroup = XTypeGroup(
    label: 'JS 插件 (.js)',
    extensions: <String>['js'],
    uniformTypeIdentifiers: <String>[
      'com.netscape.javascript-source',
      'public.source-code',
      'public.plain-text',
    ],
  );

  Future<void> _loadLocalJsFile() async {
    try {
      final file = widget.pickSingleFileOverride != null
          ? await widget.pickSingleFileOverride!()
          : await openFile(
              acceptedTypeGroups: const <XTypeGroup>[_kJsFileGroup],
              confirmButtonText: '载入 JS 文件',
            );
      if (file == null || !mounted) return;
      final bytes = await file.readAsBytes();
      if (!mounted) return;
      final content = utf8.decode(bytes, allowMalformed: true);
      setState(() {
        _sourceController.text = content;
        _kind = PluginInputKind.source;
        _loadError = null;
      });
      _sourceFocus.requestFocus();
    } catch (err) {
      if (!mounted) return;
      setState(() => _loadError = userErrorText(err));
    }
  }

  void _openLocalDev() {
    final cb = widget.onOpenLocalDev;
    if (cb == null) return;
    Navigator.of(context).pop();
    cb();
  }

  void _pick(PluginInputKind k) {
    setState(() {
      _kind = k;
    });
    (k == PluginInputKind.link ? _linkFocus : _sourceFocus).requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isLink = _kind == PluginInputKind.link;

    return PopScope<PluginEditResult>(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _requestClose();
      },
      child: AppDialogShell(
        title: _isEdit ? '编辑「${widget.existing!.name}」' : '添加插件',
        subtitle: '两份内容分别保存，只使用选中的一种',

        onClose: _requestClose,

        fill: false,

        actions: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ui.TextButton(onPressed: _requestClose, child: const Text('取消')),
            ui.FilledButton(
              onPressed:
                  _loadingSource ||
                      _loadError != null ||
                      _ctl.text.trim().isEmpty
                  ? null
                  : () {
                      final raw = _ctl.text;
                      if (raw.trim().isEmpty) return;
                      Navigator.of(context).pop(
                        PluginEditResult(
                          kind: _kind,
                          link: _linkController.text.trim(),
                          source: _sourceController.text,
                        ),
                      );
                    },
              child: Text(_isEdit ? '保存' : '安装'),
            ),
          ],
        ),

        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  isLink ? AppIcons.link : AppIcons.code,
                  size: FontSizes.base,
                  color: colors.primary,
                ),
                const SizedBox(width: Sp.x2),
                Text(
                  _loadingSource ? '正在读取源码…' : (isLink ? '将按：链接安装' : '将按：源码安装'),
                  key: const ValueKey('plugin_edit_kind_label'),
                  style: TextStyle(
                    color: colors.primary,
                    fontWeight: FontWeights.semibold,
                  ),
                ),
              ],
            ),
            const SizedBox(height: Sp.x3),
            ui.TextField(
              key: const ValueKey('plugin-edit-link'),
              controller: _linkController,
              focusNode: _linkFocus,
              semanticLabel: '插件链接',
              onChanged: _onChanged,
              enabled: !_loadingSource,
              maxLines: 1,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: '插件链接',
                hintText: 'https://…（插件安装链接）',
              ),
            ),
            const SizedBox(height: Sp.x3),
            ui.TextField(
              key: const ValueKey('plugin-edit-source'),
              controller: _sourceController,
              focusNode: _sourceFocus,
              semanticLabel: '插件 JS 源码',
              onChanged: _onChanged,
              enabled: !_loadingSource,
              maxLines: 8,
              minLines: 5,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: FontSizes.cap,
              ),
              decoration: InputDecoration(
                border: const OutlineInputBorder(),
                labelText: '插件 JS 源码',
                hintText: '粘贴 JS 源码（需含 @id 和 @name）',
                errorText: _loadError,
              ),
            ),
            const SizedBox(height: Sp.x3),
            Wrap(
              spacing: Sp.x2,
              runSpacing: Sp.x2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '使用：',
                      style: TextStyle(
                        fontSize: FontSizes.cap,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: Sp.x1),
                    ui.ChoiceChip(
                      label: const Text('链接'),
                      selected: isLink,
                      onSelected: _loadingSource
                          ? null
                          : (_) => _pick(PluginInputKind.link),
                    ),
                    const SizedBox(width: Sp.x2),
                    ui.ChoiceChip(
                      label: const Text('源码'),
                      selected: !isLink,
                      onSelected: _loadingSource
                          ? null
                          : (_) => _pick(PluginInputKind.source),
                    ),
                  ],
                ),
                if (!_isEdit && !_loadingSource)
                  ui.TextButton(
                    key: const ValueKey('plugin-edit-load-file'),
                    onPressed: _loadLocalJsFile,
                    child: const Text('从本地文件载入'),
                  ),
                if (!_isEdit && !_loadingSource && widget.onOpenLocalDev != null)
                  ui.TextButton(
                    key: const ValueKey('plugin-edit-open-local-dev'),
                    onPressed: _openLocalDev,
                    child: const Text('批量本地 / 热重载'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

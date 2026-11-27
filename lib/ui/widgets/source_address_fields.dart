import 'package:material_ui/material_ui.dart';

import '../tokens.dart';
import 'miuix_controls.dart' as ui;
import 'app_dialog_shell.dart';
import 'overlay_motion.dart';

List<String> sourceBackupUrls(String text) => text
    .split(RegExp(r'[\r\n]+'))
    .map((value) => value.trim())
    .where((value) => value.isNotEmpty)
    .toSet()
    .toList(growable: false);

/// One address form for TVBox, live subscriptions and JS installation/editing.
class SourceAddressFields extends StatelessWidget {
  const SourceAddressFields({
    super.key,
    required this.name,
    required this.primary,
    required this.backups,
    this.enabled = true,
    this.acceptConfiguration = false,
    this.onChanged,
  });

  final TextEditingController name;
  final TextEditingController primary;
  final TextEditingController backups;
  final bool enabled;
  final bool acceptConfiguration;
  final VoidCallback? onChanged;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      ui.TextField(
        key: const ValueKey('source-address-name'),
        semanticLabel: '来源名称',
        controller: name,
        enabled: enabled,
        onChanged: (_) => onChanged?.call(),
        decoration: const InputDecoration(
          labelText: '来源名称',
          hintText: '可选，用于区分聚合来源',
        ),
      ),
      const SizedBox(height: Sp.x3),
      ui.TextField(
        key: const ValueKey('source-address-primary'),
        semanticLabel: acceptConfiguration ? '主地址或配置 JSON' : '主地址',
        controller: primary,
        enabled: enabled,
        minLines: acceptConfiguration ? 3 : 1,
        maxLines: acceptConfiguration ? 6 : 1,
        onChanged: (_) => onChanged?.call(),
        decoration: InputDecoration(
          labelText: acceptConfiguration ? '主地址或配置 JSON' : '主地址',
          hintText: 'https://',
        ),
      ),
      const SizedBox(height: Sp.x3),
      ui.TextField(
        key: const ValueKey('source-address-backups'),
        semanticLabel: '备用地址',
        controller: backups,
        enabled: enabled,
        minLines: 3,
        maxLines: 6,
        onChanged: (_) => onChanged?.call(),
        decoration: const InputDecoration(
          labelText: '备用地址',
          hintText: '每行一个，最多 8 个；主地址不可用时按顺序尝试',
        ),
      ),
    ],
  );
}

/// Draft dismissal is shared by source addresses and the JS/URL editor.
/// Neither choice persists configuration; only each form's explicit save does.
Future<bool> confirmSourceDraftDiscard(BuildContext context) async =>
    await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialogShell(
        title: '放弃未保存的修改？',
        fill: false,
        onClose: () => Navigator.of(dialogContext).pop(false),
        child: const Text('关闭后，本次修改不会保存。'),
        actions: Wrap(
          spacing: Sp.x2,
          runSpacing: Sp.x2,
          alignment: WrapAlignment.end,
          children: [
            ui.TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('继续编辑'),
            ),
            ui.FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('放弃修改'),
            ),
          ],
        ),
      ),
    ) ==
    true;

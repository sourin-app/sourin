import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../core/models.dart';
import '../../design/widgets/app_glass_dialog.dart';
import '../../design/widgets/app_text_button.dart';
import '../player_page.dart';
import '../tokens.dart';
import 'miuix_controls.dart' as ui;
import 'overlay_motion.dart';
import 'pan_share_dialog.dart';

Future<void> showPushLinkDialog(BuildContext context) async {
  final text = await showAppDialog<String>(
    context: context,
    builder: (_) => const _PushLinkDialog(),
  );
  if (text == null || !context.mounted) return;
  final address = Uri.parse(text);
  if (isPanShareUrl(text)) {
    await showPanShareDialog(context: context, initialText: text);
    return;
  }
  final local = address.scheme == 'file';
  final title = address.pathSegments.lastWhere(
    (segment) => segment.trim().isNotEmpty,
    orElse: () => local ? '推送文件' : address.host,
  );
  await Navigator.of(context, rootNavigator: true).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => PlayerPage(
        provider: 'push-link',
        id: '',
        title: title,
        localPath: local ? address.toFilePath() : null,
        pushedStream: local
            ? null
            : StreamCandidate(
                url: text,
                kind: address.path.toLowerCase().endsWith('.m3u8') ? 'hls' : '',
                label: '直连',
              ),
      ),
    ),
  );
}

class _PushLinkDialog extends StatefulWidget {
  const _PushLinkDialog();

  @override
  State<_PushLinkDialog> createState() => _PushLinkDialogState();
}

class _PushLinkDialogState extends State<_PushLinkDialog> {
  final _input = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  String? _validate(String text) {
    final uri = Uri.tryParse(text);
    if (uri == null || text.contains(RegExp(r'[\x00-\x20\x7f]'))) {
      return '请输入一条完整的链接';
    }
    if (uri.scheme == 'http' || uri.scheme == 'https') {
      return uri.host.isEmpty || uri.userInfo.isNotEmpty || text.contains('\\')
          ? '请输入有效的 HTTP 或 HTTPS 链接'
          : null;
    }
    if (uri.scheme == 'file' &&
        uri.host.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        uri.path.startsWith('/')) {
      try {
        final path = uri.toFilePath();
        final isLocal = Platform.isWindows
            ? RegExp(r'^[A-Za-z]:\\').hasMatch(path)
            : path.startsWith('/') && !path.startsWith('//');
        if (isLocal && !path.contains('\x00')) return null;
      } on UnsupportedError {
        return '请输入本机文件链接';
      } on ArgumentError {
        return '请输入本机文件链接';
      }
    }
    return '请使用 HTTP、HTTPS 或本机文件链接';
  }

  void _submit() {
    final text = _input.text.trim();
    final error = _validate(text);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) => AppGlassDialog(
    title: '打开推送链接',
    maxWidth: 520,
    content: SizedBox(
      width: 460,
      child: Material(
        type: MaterialType.transparency,
        child: ui.TextField(
          controller: _input,
          autofocus: true,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.go,
          decoration: InputDecoration(labelText: '链接', errorText: _error),
          onChanged: (_) {
            if (_error != null) setState(() => _error = null);
          },
          onSubmitted: (_) => _submit(),
        ),
      ),
    ),
    actions: Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        AppTextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        const SizedBox(width: Sp.x2),
        AppTextButton(onPressed: _submit, child: const Text('打开')),
      ],
    ),
  );
}

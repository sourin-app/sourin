import 'package:material_ui/material_ui.dart';

import '../../core/sourin_api.dart';
import '../../design/icons/app_icons.dart';
import '../settings/pan_settings_page.dart';
import '../tokens.dart';
import 'miuix_controls.dart' as ui;
import 'push_link_dialog.dart';

List<Widget> tvboxToolEntries(
  BuildContext context,
  List<TvboxToolEntry> tools,
) {
  final accounts = tools.where((tool) => tool.opensPanAccounts).firstOrNull;
  final push = tools.where((tool) => tool.opensPushLink).firstOrNull;
  return [
    if (accounts != null) ...[
      const SizedBox(height: Sp.x2),
      PanAccountsToolButton(
        label: accounts.name.trim().isEmpty ? '网盘账号设置' : accounts.name.trim(),
      ),
    ],
    if (push != null) ...[
      const SizedBox(height: Sp.x2),
      PushLinkToolButton(
        label: push.name.trim().isEmpty ? '打开推送链接' : push.name.trim(),
      ),
    ],
  ];
}

class PushLinkToolButton extends StatelessWidget {
  const PushLinkToolButton({super.key, this.label = '打开推送链接'});

  final String label;

  @override
  Widget build(BuildContext context) => ui.OutlinedButton.icon(
    onPressed: () => showPushLinkDialog(context),
    icon: const Icon(AppIcons.link, size: 16),
    label: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
  );
}

class PanAccountsToolButton extends StatelessWidget {
  const PanAccountsToolButton({super.key, this.label = '网盘账号设置'});

  final String label;

  @override
  Widget build(BuildContext context) => ui.OutlinedButton.icon(
    onPressed: () => showPanSettingsPage(context),
    icon: const Icon(AppIcons.settings_outlined, size: 16),
    label: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
  );
}

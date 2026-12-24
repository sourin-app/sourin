import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/plugin_marketplace.dart';
import '../../core/sourin_api.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import 'app_dialog_shell.dart';
import 'app_toast.dart';
import 'miuix_controls.dart' as ui;

/// 类型配色与图标元数据（暗/亮双模式自适应）。
typedef MarketplaceVisual = ({
  IconData icon,
  Color tint,
  Color background,
  String label,
});

MarketplaceVisual marketplaceVisualForPlugin(
  String type,
  ColorScheme colors,
  bool isDark,
) {
  Color soft(Color c) => c.withValues(alpha: isDark ? 0.18 : 0.11);
  return switch (type.toLowerCase()) {
    'pan' => (
      icon: AppIcons.cloud_outlined,
      tint: isDark ? const Color(0xFF64B5F6) : const Color(0xFF1976D2),
      background: soft(const Color(0xFF2196F3)),
      label: '网盘',
    ),
    'vod' || 'video-site' => (
      icon: AppIcons.movie_outlined,
      tint: isDark ? const Color(0xFF9FA8DA) : const Color(0xFF3949AB),
      background: soft(const Color(0xFF5C6BC0)),
      label: '影视扩展',
    ),
    'live' || 'iptv' => (
      icon: AppIcons.live_tv_outlined,
      tint: isDark ? const Color(0xFFFFAB91) : const Color(0xFFD84315),
      background: soft(const Color(0xFFFF7043)),
      label: '直播扩展',
    ),
    'aggregator' => (
      icon: AppIcons.hub_outlined,
      tint: isDark ? const Color(0xFF80CBC4) : const Color(0xFF00796B),
      background: soft(const Color(0xFF26A69A)),
      label: '聚合源',
    ),
    'danmaku' => (
      icon: AppIcons.subtitles_outlined,
      tint: isDark ? const Color(0xFFCE93D8) : const Color(0xFF7B1FA2),
      background: soft(const Color(0xFFAB47BC)),
      label: '弹幕源',
    ),
    'short-drama' => (
      icon: AppIcons.play_circle_outline,
      tint: isDark ? const Color(0xFFF48FB1) : const Color(0xFFC2185B),
      background: soft(const Color(0xFFEC407A)),
      label: '短剧',
    ),
    _ => (
      icon: AppIcons.extension_outlined,
      tint: colors.primary,
      background: colors.primary.withValues(alpha: isDark ? 0.18 : 0.10),
      label: type.isEmpty ? '扩展' : type,
    ),
  };
}

MarketplaceVisual marketplaceVisualForSource(ColorScheme colors, bool isDark) {
  const base = Color(0xFF26A69A);
  return (
    icon: AppIcons.hub_outlined,
    tint: isDark ? const Color(0xFF80CBC4) : const Color(0xFF00796B),
    background: base.withValues(alpha: isDark ? 0.18 : 0.11),
    label: '聚合源',
  );
}

MarketplaceVisual marketplaceVisualForLive(ColorScheme colors, bool isDark) {
  const base = Color(0xFFFF7043);
  return (
    icon: AppIcons.live_tv_outlined,
    tint: isDark ? const Color(0xFFFFAB91) : const Color(0xFFD84315),
    background: base.withValues(alpha: isDark ? 0.18 : 0.11),
    label: '直播源',
  );
}

MarketplaceVisual marketplaceVisualForLinked(ColorScheme colors, bool isDark) {
  const base = Color(0xFF7E57C2);
  return (
    icon: AppIcons.explore_outlined,
    tint: isDark ? const Color(0xFFB39DDB) : const Color(0xFF5E35B1),
    background: base.withValues(alpha: isDark ? 0.18 : 0.11),
    label: '推荐分仓',
  );
}

MarketplaceVisual marketplaceVisualForRepo(ColorScheme colors, bool isDark) => (
  icon: AppIcons.code,
  tint: colors.primary,
  background: colors.primary.withValues(alpha: isDark ? 0.18 : 0.10),
  label: 'GitHub 仓库',
);

Widget marketplaceIconBox(MarketplaceVisual visual, {double size = 40}) =>
    Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: visual.background,
        borderRadius: BorderRadius.circular(Radii.sm),
      ),
      alignment: Alignment.center,
      child: Icon(visual.icon, size: size * 0.52, color: visual.tint),
    );

Widget marketplacePill(
  BuildContext context,
  String text, {
  Color? background,
  Color? foreground,
  IconData? icon,
  bool dense = false,
}) {
  final colors = Theme.of(context).colorScheme;
  final bg = background ?? colors.surfaceContainerHighest.withValues(alpha: 0.72);
  final fg = foreground ?? colors.onSurfaceVariant;
  return Container(
    padding: EdgeInsets.symmetric(
      horizontal: dense ? 6 : Sp.x2,
      vertical: dense ? 2 : 3,
    ),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(Radii.xs),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Icon(icon, size: 12, color: fg),
          const SizedBox(width: 3),
        ],
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.2,
              fontWeight: FontWeight.w500,
              color: fg,
            ),
          ),
        ),
      ],
    ),
  );
}

String marketplaceAuthKindLabel(String authKind) => switch (authKind) {
  'github_pat' => 'GitHub 私有仓',
  'bearer_header' => 'HTTPS 口令',
  'webdav_basic' => 'WebDAV',
  _ => '私有认证',
};

/// 扩展详情弹窗（支持插件 / 聚合源 / 直播源）。
class MarketplaceDetailDialog extends StatelessWidget {
  const MarketplaceDetailDialog({
    super.key,
    required this.title,
    required this.visual,
    required this.origin,
    required this.url,
    this.version = '',
    this.description = '',
    this.statusLabel = '',
    this.isPrivate = false,
    this.loginRequired = false,
    this.sha256 = '',
    this.verifiedAt = '',
    this.path = '',
    this.csp = const [],
    this.requiresPlugins = const [],
    this.requiresCsp = const [],
    this.missingDepNames = const [],
    this.primaryActionLabel,
    this.onPrimaryAction,
  });

  final String title;
  final MarketplaceVisual visual;
  final String origin;
  final String url;
  final String version;
  final String description;
  final String statusLabel;
  final bool isPrivate;
  final bool loginRequired;
  final String sha256;
  final String verifiedAt;
  final String path;
  final List<String> csp;
  final List<String> requiresPlugins;
  final List<String> requiresCsp;
  final List<String> missingDepNames;
  final String? primaryActionLabel;
  final VoidCallback? onPrimaryAction;

  void _copy(BuildContext context, String value, String label) {
    unawaited(Clipboard.setData(ClipboardData(text: value)));
    showAppToast(context, '已复制$label');
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return AppDialogShell(
      title: title,
      subtitle: [
        visual.label,
        if (version.isNotEmpty) pluginVersionLabel(version),
        if (origin.isNotEmpty) origin,
      ].join(' · '),
      width: 560,
      onClose: () => Navigator.of(context).pop(),
      actions: Wrap(
        spacing: Sp.x2,
        children: [
          ui.TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
          if (primaryActionLabel != null && onPrimaryAction != null)
            ui.FilledButton(
              key: const ValueKey('marketplace-detail-primary-action'),
              onPressed: () {
                Navigator.of(context).pop();
                onPrimaryAction!();
              },
              child: Text(primaryActionLabel!),
            ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              marketplaceIconBox(visual, size: 48),
              const SizedBox(width: Sp.x3),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: Sp.x1 + 2,
                      runSpacing: Sp.x1,
                      children: [
                        if (statusLabel.isNotEmpty)
                          marketplacePill(
                            context,
                            statusLabel,
                            background: colors.primary.withValues(
                              alpha: isDark ? 0.22 : 0.12,
                            ),
                            foreground: colors.primary,
                          ),
                        if (isPrivate)
                          marketplacePill(
                            context,
                            '私有索引',
                            icon: AppIcons.lock_outline,
                          ),
                        if (loginRequired)
                          marketplacePill(
                            context,
                            '需登录',
                            icon: AppIcons.login,
                          ),
                        if (sha256.isNotEmpty)
                          marketplacePill(
                            context,
                            'SHA-256 已校验',
                            icon: AppIcons.check_circle_outline,
                          ),
                      ],
                    ),
                    const SizedBox(height: Sp.x2),
                    Text(
                      description.isNotEmpty
                          ? description
                          : '该条目未提供额外简介说明。',
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1.5,
                        color: colors.onSurface,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (csp.isNotEmpty) ...[
            const SizedBox(height: Sp.x4),
            _sectionLabel(context, '支持的站点能力（${csp.length}）'),
            const SizedBox(height: Sp.x2),
            Wrap(
              spacing: Sp.x1 + 2,
              runSpacing: Sp.x1 + 2,
              children: [
                for (final item in csp)
                  marketplacePill(context, '@csp $item'),
              ],
            ),
          ],
          if (requiresPlugins.isNotEmpty || requiresCsp.isNotEmpty) ...[
            const SizedBox(height: Sp.x4),
            _sectionLabel(context, '依赖关系'),
            const SizedBox(height: Sp.x2),
            Wrap(
              spacing: Sp.x1 + 2,
              runSpacing: Sp.x1 + 2,
              children: [
                for (final p in requiresPlugins)
                  marketplacePill(context, '插件：$p'),
                for (final c in requiresCsp)
                  marketplacePill(context, '能力：@csp $c'),
              ],
            ),
            if (missingDepNames.isNotEmpty) ...[
              const SizedBox(height: Sp.x2),
              Text(
                '当前缺少 ${missingDepNames.length} 个配套插件（${missingDepNames.join('、')}），导入时支持一键安装。',
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.primary,
                ),
              ),
            ],
          ],
          const SizedBox(height: Sp.x4),
          _sectionLabel(context, '来源与校验信息'),
          const SizedBox(height: Sp.x2),
          Container(
            padding: const EdgeInsets.all(Sp.x3),
            decoration: BoxDecoration(
              color: colors.surfaceContainerLow,
              borderRadius: Radii.rSm,
              border: Border.all(
                color: colors.outlineVariant.withValues(alpha: 0.65),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (origin.isNotEmpty) _metaRow(context, '来源市场', origin),
                if (path.isNotEmpty) _metaRow(context, '清单路径', path),
                if (url.isNotEmpty)
                  _metaRow(
                    context,
                    '下载地址',
                    url,
                    onCopy: () => _copy(context, url, '地址'),
                  ),
                if (sha256.isNotEmpty)
                  _metaRow(
                    context,
                    'SHA-256',
                    sha256,
                    onCopy: () => _copy(context, sha256, 'SHA-256'),
                  ),
                if (verifiedAt.isNotEmpty)
                  _metaRow(context, '最近校验', verifiedAt),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionLabel(BuildContext context, String text) => Text(
    text,
    style: TextStyle(
      fontSize: FontSizes.cap,
      fontWeight: FontWeight.w600,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
  );

  Widget _metaRow(
    BuildContext context,
    String label,
    String value, {
    VoidCallback? onCopy,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(
              label,
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: FontSizes.cap, color: colors.onSurface),
            ),
          ),
          if (onCopy != null)
            Padding(
              padding: const EdgeInsets.only(left: Sp.x1),
              child: ui.IconButton(
                tooltip: '复制$label',
                icon: Icon(
                  AppIcons.copy_all,
                  size: 16,
                  color: colors.onSurfaceVariant,
                ),
                onPressed: onCopy,
              ),
            ),
        ],
      ),
    );
  }
}

/// 市场源与加速设置二级弹窗：集中管理公开源、私有源与公开加速镜像状态。
class MarketplaceRegistryManagerDialog extends StatefulWidget {
  const MarketplaceRegistryManagerDialog({
    super.key,
    required this.registries,
    required this.mirrorPrefix,
    required this.activeRegistryId,
    required this.onAddPublic,
    required this.onAddPrivate,
    required this.onConfigureMirror,
    required this.onToggleEnabled,
    required this.onRemove,
    required this.onFilterRegistry,
  });

  final List<PluginRegistry> registries;
  final String mirrorPrefix;
  final String? activeRegistryId;
  final Future<List<PluginRegistry>?> Function(String input) onAddPublic;
  final Future<List<PluginRegistry>?> Function() onAddPrivate;
  final Future<String?> Function() onConfigureMirror;
  final Future<List<PluginRegistry>?> Function(PluginRegistry source)
  onToggleEnabled;
  final Future<List<PluginRegistry>?> Function(PluginRegistry source) onRemove;
  final ValueChanged<String?> onFilterRegistry;

  @override
  State<MarketplaceRegistryManagerDialog> createState() =>
      _MarketplaceRegistryManagerDialogState();
}

class _MarketplaceRegistryManagerDialogState
    extends State<MarketplaceRegistryManagerDialog> {
  final _publicCtrl = TextEditingController();
  late List<PluginRegistry> _registries = List<PluginRegistry>.of(
    widget.registries,
  );
  late String _mirrorPrefix = widget.mirrorPrefix;
  late String? _activeRegistryId = widget.activeRegistryId;
  bool _busy = false;

  @override
  void dispose() {
    _publicCtrl.dispose();
    super.dispose();
  }

  Future<void> _submitPublic() async {
    final input = _publicCtrl.text.trim();
    if (input.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      final updated = await widget.onAddPublic(input);
      if (!mounted) return;
      if (updated != null) {
        _publicCtrl.clear();
        setState(() => _registries = updated);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleAddPrivate() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final updated = await widget.onAddPrivate();
      if (!mounted) return;
      if (updated != null) {
        setState(() => _registries = updated);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleMirror() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final next = await widget.onConfigureMirror();
      if (!mounted) return;
      if (next != null) {
        setState(() => _mirrorPrefix = next);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleToggle(PluginRegistry source) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final updated = await widget.onToggleEnabled(source);
      if (!mounted) return;
      if (updated != null) {
        setState(() {
          _registries = updated;
          if (!updated.any((r) => r.id == _activeRegistryId && r.enabled)) {
            _activeRegistryId = null;
          }
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleRemove(PluginRegistry source) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final updated = await widget.onRemove(source);
      if (!mounted) return;
      if (updated != null) {
        setState(() {
          _registries = updated;
          if (_activeRegistryId == source.id) _activeRegistryId = null;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final enabledCount = _registries.where((r) => r.enabled).length;
    final hasMirror = _mirrorPrefix.trim().isNotEmpty;
    return AppDialogShell(
      title: '市场源与加速设置',
      subtitle: '管理公开仓库、私有索引源及公开加速镜像；私有源凭据仅存本机钥匙串。',
      width: 640,
      maxHeight: 680,
      icon: AppIcons.tune,
      closeEnabled: !_busy,
      onClose: () => Navigator.of(context).pop(),
      actions: Wrap(
        spacing: Sp.x2,
        children: [
          ui.OutlinedButton.icon(
            key: const ValueKey('marketplace-add-private'),
            onPressed: _busy ? null : _handleAddPrivate,
            icon: const Icon(AppIcons.lock_outline, size: 16),
            label: const Text('添加私有源'),
          ),
          ui.FilledButton(
            key: const ValueKey('marketplace-registries-done'),
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            child: const Text('完成'),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // 区块 1：公开加速镜像状态卡片
          Container(
            key: const ValueKey('marketplace-mirror-status-card'),
            padding: const EdgeInsets.all(Sp.x3),
            decoration: BoxDecoration(
              color: hasMirror
                  ? colors.primary.withValues(alpha: isDark ? 0.14 : 0.08)
                  : colors.surfaceContainerLow,
              borderRadius: Radii.rSm,
              border: Border.all(
                color: hasMirror
                    ? colors.primary.withValues(alpha: 0.35)
                    : colors.outlineVariant.withValues(alpha: 0.65),
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: hasMirror
                        ? colors.primary.withValues(alpha: isDark ? 0.24 : 0.14)
                        : colors.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    AppIcons.bolt_outlined,
                    size: 20,
                    color: hasMirror ? colors.primary : colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: Sp.x3),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            '公开仓库加速镜像',
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: colors.onSurface,
                            ),
                          ),
                          const SizedBox(width: Sp.x2),
                          marketplacePill(
                            context,
                            hasMirror ? '已启用' : '直连模式',
                            dense: true,
                            background: hasMirror
                                ? colors.primary.withValues(
                                    alpha: isDark ? 0.25 : 0.14,
                                  )
                                : null,
                            foreground: hasMirror ? colors.primary : null,
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        hasMirror
                            ? _mirrorPrefix
                            : '当前直连 GitHub / CDN（镜像仅作用于公开源且配合 SHA-256 校验）',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: FontSizes.cap,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: Sp.x2),
                ui.OutlinedButton(
                  key: const ValueKey('marketplace-mirror-btn'),
                  onPressed: _busy ? null : _handleMirror,
                  child: Text(hasMirror ? '修改' : '配置'),
                ),
              ],
            ),
          ),
          const SizedBox(height: Sp.x4),

          // 区块 2：快速加入公开市场源
          Row(
            children: [
              Expanded(
                child: ui.TextField(
                  key: const ValueKey('marketplace-add-public-input'),
                  controller: _publicCtrl,
                  enabled: !_busy,
                  decoration: const InputDecoration(
                    hintText: '输入公开仓库（owner/repo）或索引清单地址',
                    isDense: true,
                  ),
                  onSubmitted: (_) => unawaited(_submitPublic()),
                ),
              ),
              const SizedBox(width: Sp.x2),
              ui.OutlinedButton(
                key: const ValueKey('marketplace-add-public-submit'),
                onPressed: _busy ? null : _submitPublic,
                child: const Text('加入公开源'),
              ),
            ],
          ),
          const SizedBox(height: Sp.x4),

          // 区块 3：已订阅市场源列表
          Row(
            children: [
              Text(
                '已订阅市场源（$enabledCount/${_registries.length} 已启用）',
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  fontWeight: FontWeight.w600,
                  color: colors.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              if (_activeRegistryId != null)
                ui.TextButton(
                  onPressed: _busy
                      ? null
                      : () {
                          setState(() => _activeRegistryId = null);
                          widget.onFilterRegistry(null);
                        },
                  child: const Text('清除来源筛选'),
                ),
            ],
          ),
          const SizedBox(height: Sp.x2),
          if (_registries.isEmpty)
            Container(
              padding: const EdgeInsets.all(Sp.x4),
              decoration: BoxDecoration(
                color: colors.surfaceContainerLow,
                borderRadius: Radii.rSm,
                border: Border.all(
                  color: colors.outlineVariant.withValues(alpha: 0.55),
                ),
              ),
              child: Text(
                '尚未添加自定义市场源，当前默认展示内置社区源。你可以在上方输入公开仓库，或点击左下角「添加私有源」。',
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurfaceVariant,
                ),
              ),
            )
          else
            Column(
              children: [
                for (final source in _registries)
                  _buildRegistryRow(context, source),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildRegistryRow(BuildContext context, PluginRegistry source) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final filtered = _activeRegistryId == source.id;
    return Container(
      margin: const EdgeInsets.only(bottom: Sp.x2),
      padding: const EdgeInsets.symmetric(horizontal: Sp.x3, vertical: Sp.x2),
      decoration: BoxDecoration(
        color: filtered
            ? colors.primary.withValues(alpha: isDark ? 0.14 : 0.08)
            : colors.surfaceContainerLow,
        borderRadius: Radii.rSm,
        border: Border.all(
          color: filtered
              ? colors.primary.withValues(alpha: 0.45)
              : colors.outlineVariant.withValues(alpha: 0.6),
        ),
      ),
      child: Row(
        children: [
          Icon(
            source.private ? AppIcons.lock_outline : AppIcons.hub_outlined,
            size: 18,
            color: source.enabled ? colors.primary : colors.onSurfaceVariant,
          ),
          const SizedBox(width: Sp.x2 + 2),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: Sp.x1 + 2,
                  runSpacing: Sp.x1,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      source.name,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: source.enabled
                            ? colors.onSurface
                            : colors.onSurfaceVariant,
                      ),
                    ),
                    if (source.private)
                      marketplacePill(
                        context,
                        marketplaceAuthKindLabel(source.authKind),
                        dense: true,
                      ),
                    if (!source.enabled)
                      marketplacePill(context, '已停用', dense: true),
                  ],
                ),
                if (source.input.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    source.input,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: Sp.x2),
          if (source.enabled)
            ui.TextButton(
              key: ValueKey('registry-filter:${source.id}'),
              onPressed: _busy
                  ? null
                  : () {
                      final next = filtered ? null : source.id;
                      setState(() => _activeRegistryId = next);
                      widget.onFilterRegistry(next);
                    },
              child: Text(filtered ? '查看全部' : '仅看此源'),
            ),
          ui.TextButton(
            key: ValueKey('registry-toggle:${source.id}'),
            onPressed: _busy ? null : () => _handleToggle(source),
            child: Text(source.enabled ? '停用' : '启用'),
          ),
          ui.IconButton(
            tooltip: '移除市场源',
            key: ValueKey('registry-remove:${source.id}'),
            icon: const Icon(AppIcons.close, size: 18),
            onPressed: _busy ? null : () => _handleRemove(source),
          ),
        ],
      ),
    );
  }
}

typedef PrivateRegistryFormResult = ({
  String input,
  String name,
  String authKind,
  String token,
  String username,
});

class PrivateRegistryDialog extends StatefulWidget {
  const PrivateRegistryDialog({super.key});

  @override
  State<PrivateRegistryDialog> createState() => _PrivateRegistryDialogState();
}

class _PrivateRegistryDialogState extends State<PrivateRegistryDialog> {
  final _inputCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  final _tokenCtrl = TextEditingController();
  final _userCtrl = TextEditingController();
  String _authKind = 'github_pat';

  @override
  void dispose() {
    _inputCtrl.dispose();
    _nameCtrl.dispose();
    _tokenCtrl.dispose();
    _userCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    Navigator.of(context).pop<PrivateRegistryFormResult>((
      input: _inputCtrl.text.trim(),
      name: _nameCtrl.text.trim(),
      authKind: _authKind,
      token: _tokenCtrl.text.trim(),
      username: _userCtrl.text.trim(),
    ));
  }

  @override
  Widget build(BuildContext context) => AppDialogShell(
    title: '添加私有索引源',
    subtitle: '凭据仅存入本机系统钥匙串，不写入明文配置、不经过公开加速镜像。',
    onClose: () => Navigator.of(context).pop(),
    actions: Wrap(
      spacing: Sp.x2,
      children: [
        ui.TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        ui.FilledButton(
          key: const ValueKey('private-registry-submit'),
          onPressed: _submit,
          child: const Text('验证并加入'),
        ),
      ],
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: Sp.x2,
          runSpacing: Sp.x1,
          children: [
            ui.ChoiceChip(
              label: const Text('GitHub 私有仓'),
              selected: _authKind == 'github_pat',
              onSelected: (_) => setState(() => _authKind = 'github_pat'),
            ),
            ui.ChoiceChip(
              label: const Text('自建 HTTPS 口令'),
              selected: _authKind == 'bearer_header',
              onSelected: (_) => setState(() => _authKind = 'bearer_header'),
            ),
            ui.ChoiceChip(
              label: const Text('WebDAV 目录'),
              selected: _authKind == 'webdav_basic',
              onSelected: (_) => setState(() => _authKind = 'webdav_basic'),
            ),
          ],
        ),
        const SizedBox(height: Sp.x3),
        ui.TextField(
          key: const ValueKey('private-registry-input'),
          controller: _inputCtrl,
          decoration: InputDecoration(
            labelText: _authKind == 'github_pat'
                ? '私有仓库（owner/repo）'
                : _authKind == 'webdav_basic'
                ? 'WebDAV 目录或清单地址'
                : '清单或目录 HTTPS 地址',
            hintText: _authKind == 'github_pat'
                ? '例如 your-name/my-private-sourin'
                : '例如 https://example.com/sourin/sourin-index.json',
            isDense: true,
          ),
        ),
        const SizedBox(height: Sp.x2),
        ui.TextField(
          key: const ValueKey('private-registry-name'),
          controller: _nameCtrl,
          decoration: const InputDecoration(
            labelText: '显示名称（可选）',
            hintText: '留空使用默认名称',
            isDense: true,
          ),
        ),
        if (_authKind == 'webdav_basic') ...[
          const SizedBox(height: Sp.x2),
          ui.TextField(
            key: const ValueKey('private-registry-user'),
            controller: _userCtrl,
            decoration: const InputDecoration(
              labelText: 'WebDAV 用户名',
              isDense: true,
            ),
          ),
        ],
        const SizedBox(height: Sp.x2),
        ui.TextField(
          key: const ValueKey('private-registry-token'),
          controller: _tokenCtrl,
          obscureText: true,
          decoration: InputDecoration(
            labelText: _authKind == 'github_pat'
                ? '只读 Fine-grained PAT（仅授予单仓 Contents 只读）'
                : _authKind == 'webdav_basic'
                ? 'WebDAV 应用密码'
                : 'Authorization Bearer 口令',
            isDense: true,
          ),
        ),
      ],
    ),
  );
}

class MirrorSettingsDialog extends StatefulWidget {
  const MirrorSettingsDialog({super.key, required this.initialValue});
  final String initialValue;

  @override
  State<MirrorSettingsDialog> createState() => _MirrorSettingsDialogState();
}

class _MirrorSettingsDialogState extends State<MirrorSettingsDialog> {
  late final TextEditingController _ctrl = TextEditingController(
    text: widget.initialValue,
  );

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AppDialogShell(
    title: '公开仓库加速镜像',
    subtitle: '仅用于公开市场源并配合 sha256 校验，绝不用于私有市场源。留空则直连 GitHub / CDN。',
    onClose: () => Navigator.of(context).pop(),
    actions: Wrap(
      spacing: Sp.x2,
      children: [
        if (widget.initialValue.trim().isNotEmpty)
          ui.TextButton(
            key: const ValueKey('marketplace-mirror-clear'),
            onPressed: () => Navigator.of(context).pop(''),
            child: const Text('恢复直连'),
          ),
        ui.TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        ui.FilledButton(
          key: const ValueKey('marketplace-mirror-save'),
          onPressed: () => Navigator.of(context).pop(_ctrl.text.trim()),
          child: const Text('保存'),
        ),
      ],
    ),
    child: ui.TextField(
      key: const ValueKey('marketplace-mirror-input'),
      controller: _ctrl,
      decoration: const InputDecoration(
        labelText: 'HTTPS 加速前缀（可选）',
        hintText: '例如 https://mirror.example.org',
        isDense: true,
      ),
    ),
  );
}

import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';

import '../../core/models.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import '../widgets/app_inline_spinner.dart';
import '../widgets/qr_view.dart';
import 'tv_focus_surface.dart';

const List<String> kTvSearchAlphabetKeys = <String>[
  'A', 'B', 'C', 'D', 'E', 'F',
  'G', 'H', 'I', 'J', 'K', 'L',
  'M', 'N', 'O', 'P', 'Q', 'R',
  'S', 'T', 'U', 'V', 'W', 'X',
  'Y', 'Z', '0', '1', '2', '3',
  '4', '5', '6', '7', '8', '9',
];

const List<String> kTvSearchDefaultHotKeywords = <String>[
  '科幻',
  '悬疑',
  '动画',
  '喜剧',
];

class TvSearchKeyboard extends StatelessWidget {
  const TvSearchKeyboard({
    super.key,
    required this.keyword,
    required this.searching,
    required this.canSearch,
    required this.onAppendChar,
    required this.onBackspace,
    required this.onClear,
    required this.onSubmit,
    required this.onSelectKeyword,
    this.historyKeywords = const <String>[],
    this.hotKeywords = kTvSearchDefaultHotKeywords,
    this.remoteStatus,
    this.remoteLoading = false,
    this.onRefreshRemote,
    this.autofocusFirstKey = true,
  });

  final String keyword;
  final bool searching;
  final bool canSearch;
  final ValueChanged<String> onAppendChar;
  final VoidCallback onBackspace;
  final VoidCallback onClear;
  final VoidCallback onSubmit;
  final ValueChanged<String> onSelectKeyword;
  final List<String> historyKeywords;
  final List<String> hotKeywords;
  final RemoteStatus? remoteStatus;
  final bool remoteLoading;
  final VoidCallback? onRefreshRemote;
  final bool autofocusFirstKey;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final miuixColors = miuix.MiuixTheme.of(context).colors;
    final trimmed = keyword.trim();

    return FocusTraversalGroup(
      policy: WidgetOrderTraversalPolicy(),
      child: SingleChildScrollView(
        key: const ValueKey<String>('tv-search-control-scroll'),
        padding: const EdgeInsets.fromLTRB(Sp.x4, Sp.x4, Sp.x3, Sp.x8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(AppIcons.search, size: 20, color: colors.primary),
                const SizedBox(width: Sp.x2),
                Text(
                  '搜索',
                  key: const ValueKey<String>('tv-search-page-title'),
                  style: TextStyle(
                    fontSize: FontSizes.lg,
                    fontWeight: FontWeights.semibold,
                    color: colors.onSurface,
                  ),
                ),
              ],
            ),
            const SizedBox(height: Sp.x3),
            _buildKeywordPreview(colors, miuixColors, trimmed),
            const SizedBox(height: Sp.x3),
            _buildActionButtons(colors, trimmed),
            const SizedBox(height: Sp.x3),
            _buildKeyGrid(colors),
            if (historyKeywords.isNotEmpty) ...<Widget>[
              const SizedBox(height: Sp.x4),
              _buildKeywordChipsSection(
                colors,
                title: '最近搜索',
                keyPrefix: 'tv-search-history',
                keywords: historyKeywords,
              ),
            ],
            if (hotKeywords.isNotEmpty) ...<Widget>[
              const SizedBox(height: Sp.x3),
              _buildKeywordChipsSection(
                colors,
                title: '快捷热词',
                keyPrefix: 'tv-search-hot',
                keywords: hotKeywords,
              ),
            ],
            const SizedBox(height: Sp.x4),
            _TvSearchRemoteQrCard(
              status: remoteStatus,
              loading: remoteLoading,
              onRefresh: onRefreshRemote,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildKeywordPreview(
    ColorScheme colors,
    miuix.MiuixColors miuixColors,
    String trimmed,
  ) {
    return Container(
      key: const ValueKey<String>('tv-search-keyword-preview'),
      constraints: const BoxConstraints(minHeight: 48),
      padding: const EdgeInsets.symmetric(horizontal: Sp.x3, vertical: Sp.x2),
      decoration: BoxDecoration(
        color: miuixColors.surface,
        borderRadius: Radii.rMd,
        border: Border.all(
          color: trimmed.isNotEmpty
              ? colors.primary.withValues(alpha: 0.65)
              : colors.outlineVariant.withValues(alpha: 0.65),
          width: 1.5,
        ),
      ),
      alignment: Alignment.centerLeft,
      child: Text(
        keyword.isEmpty ? '按键盘输入片名或手机扫码搜片' : keyword,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: FontSizes.base,
          fontWeight: keyword.isEmpty ? FontWeight.w400 : FontWeight.w600,
          color: keyword.isEmpty ? colors.onSurfaceVariant : colors.onSurface,
        ),
      ),
    );
  }

  Widget _buildActionButtons(ColorScheme colors, String trimmed) {
    final canBackspace = keyword.isNotEmpty;
    final submitEnabled = canSearch && !searching && trimmed.isNotEmpty;
    return Row(
      children: <Widget>[
        Expanded(
          child: _TvActionKeyButton(
            key: const ValueKey<String>('tv-search-backspace'),
            label: '退格',
            icon: AppIcons.backspace_outlined,
            enabled: canBackspace,
            onPressed: canBackspace ? onBackspace : null,
          ),
        ),
        const SizedBox(width: Sp.x2),
        Expanded(
          child: _TvActionKeyButton(
            key: const ValueKey<String>('tv-search-clear'),
            label: '清空',
            icon: AppIcons.close,
            enabled: canBackspace,
            onPressed: canBackspace ? onClear : null,
          ),
        ),
        const SizedBox(width: Sp.x2),
        Expanded(
          child: _TvActionKeyButton(
            key: const ValueKey<String>('tv-search-submit'),
            label: searching ? '搜索中' : '搜索',
            icon: AppIcons.search,
            primary: true,
            enabled: submitEnabled,
            onPressed: submitEnabled ? onSubmit : null,
          ),
        ),
      ],
    );
  }

  Widget _buildKeyGrid(ColorScheme colors) {
    const columns = 6;
    final rowCount = (kTvSearchAlphabetKeys.length / columns).ceil();
    return Column(
      key: const ValueKey<String>('tv-search-key-grid'),
      children: <Widget>[
        for (var row = 0; row < rowCount; row++) ...<Widget>[
          if (row > 0) const SizedBox(height: Sp.x1 + 2),
          Row(
            children: <Widget>[
              for (var col = 0; col < columns; col++) ...<Widget>[
                if (col > 0) const SizedBox(width: Sp.x1 + 2),
                Expanded(
                  child: _buildSingleKey(
                    colors,
                    kTvSearchAlphabetKeys[row * columns + col],
                    autofocus: autofocusFirstKey && row == 0 && col == 0,
                  ),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildSingleKey(
    ColorScheme colors,
    String char, {
    required bool autofocus,
  }) {
    return TvFocusSurface(
      key: ValueKey<String>('tv-search-key-$char'),
      autofocus: autofocus,
      borderRadius: Radii.rSm,
      focusScale: 1.08,
      excludeChildFocus: true,
      onActivate: () => onAppendChar(char),
      child: Material(
        color: colors.surfaceContainerHigh,
        borderRadius: Radii.rSm,
        child: InkWell(
          borderRadius: Radii.rSm,
          onTap: () => onAppendChar(char),
          child: SizedBox(
            height: 42,
            child: Center(
              child: Text(
                char,
                style: TextStyle(
                  fontSize: FontSizes.base,
                  fontWeight: FontWeights.semibold,
                  color: colors.onSurface,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildKeywordChipsSection(
    ColorScheme colors, {
    required String title,
    required String keyPrefix,
    required List<String> keywords,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          title,
          style: TextStyle(
            fontSize: FontSizes.cap,
            fontWeight: FontWeights.semibold,
            color: colors.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Sp.x2),
        Wrap(
          spacing: Sp.x2,
          runSpacing: Sp.x2,
          children: <Widget>[
            for (final kw in keywords)
              TvFocusSurface(
                key: ValueKey<String>('$keyPrefix-$kw'),
                borderRadius: Radii.rSm,
                focusScale: 1.05,
                excludeChildFocus: true,
                onActivate: () => onSelectKeyword(kw),
                child: Material(
                  color: colors.surfaceContainerHighest.withValues(alpha: 0.7),
                  borderRadius: Radii.rSm,
                  child: InkWell(
                    borderRadius: Radii.rSm,
                    onTap: () => onSelectKeyword(kw),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Sp.x3,
                        vertical: Sp.x1 + 2,
                      ),
                      child: Text(
                        kw,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: FontSizes.cap,
                          fontWeight: FontWeight.w500,
                          color: colors.onSurface,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _TvActionKeyButton extends StatelessWidget {
  const _TvActionKeyButton({
    super.key,
    required this.label,
    required this.icon,
    required this.enabled,
    required this.onPressed,
    this.primary = false,
  });

  final String label;
  final IconData icon;
  final bool enabled;
  final VoidCallback? onPressed;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final bg = primary
        ? (enabled
              ? colors.primary
              : colors.primary.withValues(alpha: 0.35))
        : (enabled
              ? colors.surfaceContainerHighest
              : colors.surfaceContainerHighest.withValues(alpha: 0.45));
    final fg = primary
        ? colors.onPrimary.withValues(alpha: enabled ? 1.0 : 0.65)
        : colors.onSurface.withValues(alpha: enabled ? 1.0 : 0.45);

    return TvFocusSurface(
      borderRadius: Radii.rSm,
      focusScale: 1.05,
      enabled: enabled,
      excludeChildFocus: true,
      onActivate: onPressed,
      child: Material(
        color: bg,
        borderRadius: Radii.rSm,
        child: InkWell(
          borderRadius: Radii.rSm,
          onTap: onPressed,
          child: SizedBox(
            height: 40,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                Icon(icon, size: 15, color: fg),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      fontWeight: FontWeights.semibold,
                      color: fg,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TvSearchRemoteQrCard extends StatelessWidget {
  const _TvSearchRemoteQrCard({
    required this.status,
    required this.loading,
    required this.onRefresh,
  });

  final RemoteStatus? status;
  final bool loading;
  final VoidCallback? onRefresh;

  String _formatPin(String raw) {
    final trimmed = raw.trim();
    if (trimmed.length == 6) {
      return '${trimmed.substring(0, 3)} ${trimmed.substring(3)}';
    }
    return trimmed;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final st = status;
    final running = st != null && st.running;
    final hasQr = running && st.qrSvg.trim().isNotEmpty;
    final urlText = st?.url.trim() ?? '';
    final pinText = st?.pin.trim() ?? '';
    final deviceName = st?.deviceName.trim() ?? '';

    return Container(
      key: const ValueKey<String>('tv-search-remote-qr-card'),
      padding: const EdgeInsets.all(Sp.x3),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: Radii.rMd,
        border: Border.all(
          color: colors.outlineVariant.withValues(alpha: 0.55),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(AppIcons.wifi_tethering, size: 16, color: colors.primary),
              const SizedBox(width: Sp.x2),
              Expanded(
                child: Text(
                  '手机扫码搜片',
                  style: TextStyle(
                    fontSize: FontSizes.sm,
                    fontWeight: FontWeights.semibold,
                    color: colors.onSurface,
                  ),
                ),
              ),
              if (onRefresh != null)
                TvFocusSurface(
                  key: const ValueKey<String>('tv-search-remote-refresh'),
                  borderRadius: Radii.rSm,
                  focusScale: 1.06,
                  excludeChildFocus: true,
                  onActivate: onRefresh,
                  child: Material(
                    color: colors.surfaceContainerHighest.withValues(alpha: 0.65),
                    borderRadius: Radii.rSm,
                    child: InkWell(
                      borderRadius: Radii.rSm,
                      onTap: onRefresh,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Sp.x2,
                          vertical: 4,
                        ),
                        child: Text(
                          '刷新',
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            color: colors.primary,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: Sp.x2),
          if (loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: Sp.x3),
              child: Center(child: AppInlineSpinner(size: 18)),
            )
          else if (running)
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                Container(
                  padding: const EdgeInsets.all(6),
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    borderRadius: Radii.rSm,
                  ),
                  child: hasQr
                      ? QrView(
                          key: const ValueKey<String>('tv-search-remote-qr'),
                          svg: st.qrSvg,
                          size: 96,
                          fallback: SizedBox(
                            width: 96,
                            height: 96,
                            child: Center(
                              child: Icon(
                                AppIcons.wifi_tethering,
                                size: 28,
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ),
                        )
                      : SizedBox(
                          width: 96,
                          height: 96,
                          child: Center(
                            child: Icon(
                              AppIcons.wifi_tethering,
                              size: 28,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                ),
                const SizedBox(width: Sp.x3),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      if (deviceName.isNotEmpty) ...<Widget>[
                        Text(
                          '设备：$deviceName',
                          key: const ValueKey<String>(
                            'tv-search-remote-device-name',
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            fontWeight: FontWeights.semibold,
                            color: colors.onSurface,
                          ),
                        ),
                        const SizedBox(height: 4),
                      ],
                      if (urlText.isNotEmpty)
                        Text(
                          urlText,
                          key: const ValueKey<String>('tv-search-remote-url'),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            fontWeight: FontWeight.w500,
                            color: colors.primary,
                          ),
                        ),
                      if (pinText.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 4),
                        Text(
                          '配对码：${_formatPin(pinText)}',
                          key: const ValueKey<String>('tv-search-remote-pin'),
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            fontWeight: FontWeights.semibold,
                            color: colors.onSurface,
                          ),
                        ),
                      ],
                      const SizedBox(height: 4),
                      Text(
                        st.reachable
                            ? '扫码输入中文片名，电视自动搜索'
                            : '请确认电视与手机连入同一 Wi-Fi',
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            )
          else
            Text(
              '在「设置 → 局域网遥控」开启后，可用手机扫码直接推送中文片名搜片',
              key: const ValueKey<String>('tv-search-remote-offline-hint'),
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
                height: 1.4,
              ),
            ),
        ],
      ),
    );
  }
}

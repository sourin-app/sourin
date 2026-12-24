import 'dart:async';

import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';

import '../../core/sourin_api.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import '../widgets/app_inline_spinner.dart';
import '../widgets/miuix_controls.dart' as ui;
import '../widgets/qr_view.dart';
import 'tv_focus_surface.dart';

typedef TvRemoteStatusLoader = Future<RemoteStatus> Function();
typedef TvRemoteStarter = Future<RemoteStatus> Function();

class TvEmptySourceGuide extends StatefulWidget {
  const TvEmptySourceGuide({
    super.key,
    this.title = '还没有可用的内容源',
    this.subtitle = '用手机扫码进入局域网遥控页，直接推送 TVBox 或直播源链接即可开看',
    this.onRefreshSources,
    this.onManageSources,
    this.remoteStatusLoader,
    this.remoteStarter,
    this.autofocusPrimary = true,
  });

  final String title;
  final String subtitle;
  final Future<void> Function()? onRefreshSources;
  final VoidCallback? onManageSources;
  final TvRemoteStatusLoader? remoteStatusLoader;
  final TvRemoteStarter? remoteStarter;
  final bool autofocusPrimary;

  @override
  State<TvEmptySourceGuide> createState() => _TvEmptySourceGuideState();
}

class _TvEmptySourceGuideState extends State<TvEmptySourceGuide> {
  RemoteStatus? _status;
  bool _loading = true;
  bool _refreshing = false;
  String? _hint;

  @override
  void initState() {
    super.initState();
    unawaited(_loadRemoteStatus(autoStart: true));
  }

  Future<void> _loadRemoteStatus({required bool autoStart}) async {
    if (mounted) {
      setState(() {
        _loading = _status == null;
        _hint = null;
      });
    }
    final loader = widget.remoteStatusLoader ?? SourinApi.remoteStatus;
    final starter = widget.remoteStarter ?? SourinApi.remoteStart;
    RemoteStatus? resolved;
    try {
      resolved = await loader();
      if (!resolved.running && autoStart) {
        try {
          resolved = await starter();
        } catch (_) {
          // 保持原有状态与提示，避免无源页面抛出异常。
        }
      }
    } catch (_) {
      if (autoStart) {
        try {
          resolved = await starter();
        } catch (_) {
          resolved = null;
        }
      }
    }
    if (!mounted) return;
    setState(() {
      _status = resolved;
      _loading = false;
      if (resolved == null || !resolved.running) {
        _hint = '局域网遥控服务暂未启动，请按「刷新状态」重试或前往源管理手动导入';
      } else if (!resolved.reachable) {
        _hint = '未检测到局域网连接，请确认电视与手机连入同一 Wi-Fi';
      }
    });
  }

  Future<void> _handleRefresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await Future.wait<void>([
        _loadRemoteStatus(autoStart: true),
        if (widget.onRefreshSources != null)
          widget.onRefreshSources!().catchError((_) {}),
      ]);
    } finally {
      if (mounted) {
        setState(() => _refreshing = false);
      }
    }
  }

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
    final isDark = colors.brightness == Brightness.dark;
    final status = _status;
    final hasQr =
        status != null && status.running && status.qrSvg.trim().isNotEmpty;
    final urlText = status?.url.trim() ?? '';
    final pinText = status?.pin.trim() ?? '';
    final fixedPin = status?.fixedPin?.trim() ?? '';

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1020),
        child: miuix.MiuixCard(
          key: const ValueKey<String>('tv-empty-source-guide'),
          child: Padding(
            padding: const EdgeInsets.all(Sp.x8),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final twoColumns = constraints.maxWidth >= 720;
                final guideColumn = _buildStepsColumn(
                  context,
                  colors: colors,
                  status: status,
                );
                final qrPanel = _buildQrPanel(
                  context,
                  colors: colors,
                  isDark: isDark,
                  status: status,
                  hasQr: hasQr,
                  urlText: urlText,
                  pinText: pinText,
                  fixedPin: fixedPin,
                );

                if (twoColumns) {
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(flex: 6, child: guideColumn),
                      const SizedBox(width: Sp.x8),
                      Expanded(flex: 5, child: qrPanel),
                    ],
                  );
                }
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    guideColumn,
                    const SizedBox(height: Sp.x6),
                    qrPanel,
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStepsColumn(
    BuildContext context, {
    required ColorScheme colors,
    required RemoteStatus? status,
  }) {
    const steps = <({String index, String title, String detail})>[
      (
        index: '1',
        title: '手机连接同一 Wi-Fi',
        detail: '确保手机与当前电视/盒子处于同一局域网环境',
      ),
      (
        index: '2',
        title: '扫码打开遥控页 → 推送源',
        detail: '用手机扫右侧二维码，或在浏览器输入下方局域网地址并填写配对码',
      ),
      (
        index: '3',
        title: '粘贴 TVBox 或直播链接一键导入',
        detail: '推送完成后电视端会自动同步源列表，也可按「刷新状态」立即检测',
      ),
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: colors.primary.withValues(alpha: 0.16),
                borderRadius: Radii.rSm,
              ),
              child: Icon(AppIcons.tv, color: colors.primary, size: 24),
            ),
            const SizedBox(width: Sp.x3),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.title,
                    style: TextStyle(
                      fontSize: FontSizes.lg,
                      fontWeight: FontWeights.semibold,
                      color: colors.onSurface,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    widget.subtitle,
                    style: TextStyle(
                      fontSize: FontSizes.sm,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: Sp.x6),
        for (var i = 0; i < steps.length; i++) ...[
          if (i > 0) const SizedBox(height: Sp.x3),
          _StepRow(
            index: steps[i].index,
            title: steps[i].title,
            detail: steps[i].detail,
          ),
        ],
        if (_hint != null) ...[
          const SizedBox(height: Sp.x4),
          Container(
            key: const ValueKey<String>('tv-empty-guide-hint'),
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: Sp.x3,
              vertical: Sp.x2,
            ),
            decoration: BoxDecoration(
              color: colors.surfaceContainerHighest.withValues(alpha: 0.65),
              borderRadius: Radii.rSm,
            ),
            child: Text(
              _hint!,
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
        ],
        const SizedBox(height: Sp.x6),
        Wrap(
          spacing: Sp.x3,
          runSpacing: Sp.x3,
          children: [
            TvFocusSurface(
              key: const ValueKey<String>('tv-empty-guide-refresh'),
              autofocus: widget.autofocusPrimary,
              borderRadius: Radii.rSm,
              excludeChildFocus: true,
              onActivate: _refreshing ? null : () => unawaited(_handleRefresh()),
              child: ui.FilledButton.icon(
                onPressed: _refreshing ? null : () => unawaited(_handleRefresh()),
                icon: _refreshing
                    ? const AppInlineSpinner(size: 16)
                    : const Icon(AppIcons.refresh, size: 18),
                label: Text(_refreshing ? '正在检测…' : '刷新状态'),
              ),
            ),
            if (widget.onManageSources != null)
              TvFocusSurface(
                key: const ValueKey<String>('tv-empty-guide-manage'),
                borderRadius: Radii.rSm,
                excludeChildFocus: true,
                onActivate: widget.onManageSources,
                child: ui.OutlinedButton.icon(
                  onPressed: widget.onManageSources,
                  icon: const Icon(AppIcons.settings_outlined, size: 18),
                  label: const Text('手动管理源'),
                ),
              ),
          ],
        ),
        if (status != null && status.running && !status.reachable) ...[
          const SizedBox(height: Sp.x2),
          Text(
            '当前地址为本机回环地址，请检查电视 Wi-Fi 或网线连接',
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildQrPanel(
    BuildContext context, {
    required ColorScheme colors,
    required bool isDark,
    required RemoteStatus? status,
    required bool hasQr,
    required String urlText,
    required String pinText,
    required String fixedPin,
  }) {
    final panelBg = colors.surfaceContainerLow;
    return Container(
      key: const ValueKey<String>('tv-empty-guide-qr-panel'),
      padding: const EdgeInsets.all(Sp.x5),
      decoration: BoxDecoration(
        color: panelBg,
        borderRadius: Radii.rMd,
        border: Border.all(
          color: colors.outlineVariant.withValues(alpha: isDark ? 0.42 : 0.65),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(Sp.x3),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: Radii.rSm,
              border: Border.all(
                color: colors.outlineVariant.withValues(alpha: 0.35),
              ),
            ),
            child: _loading
                ? const SizedBox(
                    width: 176,
                    height: 176,
                    child: Center(child: AppInlineSpinner(size: 24)),
                  )
                : (hasQr && status != null)
                    ? QrView(
                        key: const ValueKey<String>('tv-empty-guide-qr'),
                        svg: status.qrSvg,
                        size: 176,
                        fallback: _QrUnavailableFallback(url: urlText),
                      )
                    : _QrUnavailableFallback(url: urlText),
          ),
          const SizedBox(height: Sp.x4),
          Text(
            '手机扫码打开局域网遥控页',
            style: TextStyle(
              fontSize: FontSizes.sm,
              fontWeight: FontWeights.semibold,
              color: colors.onSurface,
            ),
          ),
          if (status != null && status.deviceName.trim().isNotEmpty) ...[
            const SizedBox(height: Sp.x1),
            Text(
              '当前设备：${status.deviceType == 'tv' ? 'TV · ' : status.deviceType == 'desktop' ? '电脑 · ' : ''}${status.deviceName.trim()}',
              key: const Key('tv-empty-guide-device'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
          if (urlText.isNotEmpty) ...[
            const SizedBox(height: Sp.x2),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(
                horizontal: Sp.x3,
                vertical: Sp.x2,
              ),
              decoration: BoxDecoration(
                color: colors.surfaceContainerHighest.withValues(alpha: 0.55),
                borderRadius: Radii.rSm,
              ),
              child: Text(
                urlText,
                key: const ValueKey<String>('tv-empty-guide-url'),
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  fontWeight: FontWeights.semibold,
                  color: colors.primary,
                ),
              ),
            ),
          ],
          if (pinText.isNotEmpty) ...[
            const SizedBox(height: Sp.x3),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  '配对码',
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: Sp.x2),
                Container(
                  key: const ValueKey<String>('tv-empty-guide-pin'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: Sp.x3,
                    vertical: Sp.x1,
                  ),
                  decoration: BoxDecoration(
                    color: colors.primary.withValues(alpha: 0.16),
                    borderRadius: Radii.rSm,
                    border: Border.all(
                      color: colors.primary.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Text(
                    _formatPin(pinText),
                    style: TextStyle(
                      fontSize: FontSizes.base,
                      fontWeight: FontWeights.semibold,
                      letterSpacing: 1.5,
                      color: colors.primary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (fixedPin.isNotEmpty) ...[
            const SizedBox(height: Sp.x1),
            Text(
              '固定配对码：$fixedPin',
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _StepRow extends StatelessWidget {
  const _StepRow({
    required this.index,
    required this.title,
    required this.detail,
  });

  final String index;
  final String title;
  final String detail;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 26,
          height: 26,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: colors.primary.withValues(alpha: 0.18),
            shape: BoxShape.circle,
          ),
          child: Text(
            index,
            style: TextStyle(
              fontSize: FontSizes.cap,
              fontWeight: FontWeights.semibold,
              color: colors.primary,
            ),
          ),
        ),
        const SizedBox(width: Sp.x3),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  fontWeight: FontWeights.semibold,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                detail,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _QrUnavailableFallback extends StatelessWidget {
  const _QrUnavailableFallback({required this.url});

  final String url;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      width: 176,
      height: 176,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(Sp.x3),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                AppIcons.wifi_tethering,
                size: 36,
                color: colors.onSurfaceVariant,
              ),
              const SizedBox(height: Sp.x2),
              Text(
                url.isEmpty ? '等待局域网服务就绪' : '可在浏览器直接访问下方地址',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

import 'dart:async';
import 'dart:ui' as dart_ui;

import 'package:material_ui/material_ui.dart';

import '../../core/douban_autoplay_resolver.dart';
import '../../core/provider_display.dart';
import '../../core/sourin_api.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import 'cover_image.dart';
import 'miuix_controls.dart' as ui;
import 'source_switch_dialog.dart';

class DoubanDirectPlayPage extends StatefulWidget {
  const DoubanDirectPlayPage({
    super.key,
    required this.item,
    required this.playerBuilder,
    this.resolver = const DoubanAutoPlayResolver(),
    this.onPlayerRoutePushed,
    this.preferCurrentSource = false,
    this.currentProviderName,
  });

  final MediaItem item;
  final Widget Function(DoubanAutoPlayMatch match) playerBuilder;
  final DoubanAutoPlayResolver resolver;
  final void Function(Future<void> playerPopped)? onPlayerRoutePushed;
  final bool preferCurrentSource;
  final String? currentProviderName;

  @override
  State<DoubanDirectPlayPage> createState() => _DoubanDirectPlayPageState();
}

class _DoubanDirectPlayPageState extends State<DoubanDirectPlayPage> {
  static const Color _bgColor = Color(0xFF0B0D12);
  static const Color _fgPrimary = Color(0xFFF5F7FA);
  static const Color _fgSecondary = Color(0xFFA7B0BE);

  bool _cancelled = false;
  bool _loading = true;
  int _runEpoch = 0;
  DoubanAutoPlayProgress _progress = const DoubanAutoPlayProgress(
    stage: DoubanAutoPlayStage.searching,
    message: '正在从已启用源寻找可播放线路…',
  );
  DoubanAutoPlayResult? _failureResult;

  String get _catalogProviderId {
    final explicit = widget.item.provider?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    final idx = widget.item.id.indexOf(':');
    if (idx > 0) return widget.item.id.substring(0, idx).trim();
    return 'csp-douban';
  }

  DoubanAutoPlayProgress _initialProgress() {
    final title = widget.item.title.trim();
    if (widget.preferCurrentSource) {
      return DoubanAutoPlayProgress(
        stage: DoubanAutoPlayStage.probing,
        message: title.isEmpty ? '正在连接当前源播放…' : '正在连接当前源播放《$title》…',
      );
    }
    return DoubanAutoPlayProgress(
      stage: DoubanAutoPlayStage.searching,
      message: title.isEmpty
          ? '正在从已启用源寻找可播放线路…'
          : '正在从已启用源寻找《$title》可播放线路…',
    );
  }

  String get _manualSwitchProviderName {
    final explicit = widget.currentProviderName?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    return formatProviderDisplayName(
      _catalogProviderId,
      providerId: _catalogProviderId,
    );
  }

  @override
  void initState() {
    super.initState();
    _progress = _initialProgress();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_cancelled) {
        unawaited(_startResolve());
      }
    });
  }

  @override
  void dispose() {
    _cancelled = true;
    _runEpoch++;
    super.dispose();
  }

  void _cancelAndPop() {
    _cancelled = true;
    _runEpoch++;
    if (mounted) {
      Navigator.of(context).maybePop();
    }
  }

  Future<void> _startResolve({bool bypassSearchCache = false}) async {
    final epoch = ++_runEpoch;
    _cancelled = false;
    if (mounted) {
      setState(() {
        _loading = true;
        _failureResult = null;
        _progress = _initialProgress();
      });
    }

    final result = await widget.resolver.resolve(
      widget.item,
      preferCurrentSource: widget.preferCurrentSource,
      preferProviderName: widget.currentProviderName,
      bypassSearchCache: bypassSearchCache,
      isCancelled: () => _cancelled || !mounted || epoch != _runEpoch,
      onProgress: (p) {
        if (!mounted || _cancelled || epoch != _runEpoch) return;
        setState(() => _progress = p);
      },
    );

    if (!mounted || _cancelled || epoch != _runEpoch) return;

    final match = result.match;
    if (match != null) {
      final popped = Navigator.of(context).pushReplacement<void, void>(
        MaterialPageRoute<void>(
          builder: (_) => widget.playerBuilder(match),
        ),
      );
      widget.onPlayerRoutePushed?.call(popped);
      return;
    }

    setState(() {
      _loading = false;
      _failureResult = result;
    });
  }

  Future<void> _openManualSwitch() async {
    final pick = await showSourceSwitchDialog(
      context,
      title: widget.item.title,
      currentProvider: _catalogProviderId,
      currentProviderName: _manualSwitchProviderName,
    );
    if (!mounted || pick == null) return;

    final epoch = ++_runEpoch;
    _cancelled = false;
    setState(() {
      _loading = true;
      _failureResult = null;
      _progress = DoubanAutoPlayProgress(
        stage: DoubanAutoPlayStage.probing,
        message: '正在加载已选片源《${pick.title}》…',
      );
    });

    MediaDetail detail;
    try {
      detail = await widget.resolver.fetchDetail(pick.provider, pick.id);
    } catch (_) {
      detail = MediaDetail(
        id: '${pick.provider}:${pick.id}',
        title: pick.title,
        cover: widget.item.cover,
      );
    }

    if (!mounted || _cancelled || epoch != _runEpoch) return;

    var episodes = detail.episodes
        .where((e) => e.id.trim().isNotEmpty)
        .toList(growable: false);
    String? sourceCode;
    if (episodes.isEmpty && detail.sources.isNotEmpty) {
      for (final source in detail.sources) {
        final flatList = source.flattened;
        if (flatList.isEmpty) continue;
        final code = flatList.first.code.trim();
        if (code.isEmpty) continue;
        sourceCode = code;
        try {
          final fetched = await widget.resolver.fetchEpisodes(
            pick.provider,
            pick.id,
            code,
          );
          episodes = fetched
              .where((e) => e.id.trim().isNotEmpty)
              .toList(growable: false);
        } catch (_) {
          episodes = const <Episode>[];
        }
        if (episodes.isNotEmpty) break;
      }
      if (!mounted || _cancelled || epoch != _runEpoch) return;
    }
    final firstEp = episodes.isNotEmpty ? episodes.first : null;
    sourceCode ??= firstEp?.flag?.trim().isNotEmpty == true
        ? firstEp!.flag!.trim()
        : (detail.sources.isNotEmpty &&
                detail.sources.first.flattened.isNotEmpty
            ? detail.sources.first.flattened.first.code
            : null);

    final resolvedCover = firstNonEmptyCover([
      detail.cover,
      widget.item.cover,
    ]);
    final patchedDetail = ensureDetailCover(detail, resolvedCover);

    final match = DoubanAutoPlayMatch(
      provider: pick.provider,
      providerName: formatProviderDisplayName(
        pick.provider,
        providerId: pick.provider,
      ),
      mediaId: pick.id,
      title: detail.title.trim().isNotEmpty ? detail.title : pick.title,
      cover: resolvedCover,
      detail: patchedDetail,
      episodeId: firstEp?.id ?? pick.id,
      episodeTitle: firstEp?.title,
      sourceCode: sourceCode,
      episodes: episodes,
      episodeIndex: pick.episodeIndex.clamp(
        0,
        episodes.isEmpty ? 0 : episodes.length - 1,
      ),
    );

    final popped = Navigator.of(context).pushReplacement<void, void>(
      MaterialPageRoute<void>(
        builder: (_) => widget.playerBuilder(match),
      ),
    );
    widget.onPlayerRoutePushed?.call(popped);
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.item.title.trim();
    final cover = widget.item.cover?.trim() ?? '';
    final failure = _failureResult;
    final attempts = failure?.triedAttempts ?? const <DoubanAutoPlayAttempt>[];

    return Scaffold(
      backgroundColor: _bgColor,
      body: Stack(
        fit: StackFit.expand,
        children: [
          const ColoredBox(color: _bgColor),
          if (cover.isNotEmpty)
            Positioned.fill(
              child: IgnorePointer(
                child: Opacity(
                  opacity: 0.24,
                  child: ImageFiltered(
                    imageFilter: dart_ui.ImageFilter.blur(
                      sigmaX: 28,
                      sigmaY: 28,
                    ),
                    child: coverImage(
                      context,
                      url: cover,
                      layoutWidth: 720,
                      layoutHeight: 405,
                      fit: BoxFit.cover,
                      preferHighRes: true,
                      errorBuilder: (_, _, _) => const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
            ),
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      _bgColor.withValues(alpha: 0.72),
                      _bgColor.withValues(alpha: 0.56),
                      _bgColor.withValues(alpha: 0.92),
                    ],
                  ),
                ),
              ),
            ),
          ),
          SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Sp.x3,
                    Sp.x2,
                    Sp.x4,
                    Sp.x2,
                  ),
                  child: Row(
                    children: [
                      ui.IconButton(
                        key: const ValueKey<String>('douban-direct-play-back'),
                        tooltip: '返回',
                        onPressed: _cancelAndPop,
                        icon: const Icon(
                          AppIcons.arrow_back,
                          color: _fgPrimary,
                          size: 20,
                        ),
                      ),
                      const SizedBox(width: Sp.x2),
                      Expanded(
                        child: Text(
                          title.isEmpty ? '正在进入播放' : title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: _fgPrimary,
                            fontSize: FontSizes.base,
                            fontWeight: FontWeights.semibold,
                            letterSpacing: 0,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 480),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: Sp.x6),
                        child: _loading
                            ? Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const SizedBox(
                                    width: 30,
                                    height: 30,
                                    child: ui.CircularProgressIndicator(
                                      color: _fgPrimary,
                                      strokeWidth: 2.5,
                                    ),
                                  ),
                                  const SizedBox(height: Sp.x5),
                                  Text(
                                    _progress.message,
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      color: _fgPrimary,
                                      fontSize: FontSizes.sm,
                                      fontWeight: FontWeights.semibold,
                                      letterSpacing: 0,
                                    ),
                                  ),
                                  if (_progress.searchedSources > 0 ||
                                      _progress.triedCount > 0) ...[
                                    const SizedBox(height: Sp.x2),
                                    Text(
                                      '已搜索 ${_progress.searchedSources} 个源 · 已尝试 ${_progress.triedCount} 个源',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: _fgSecondary.withValues(
                                          alpha: 0.82,
                                        ),
                                        fontSize: FontSizes.cap,
                                        letterSpacing: 0,
                                      ),
                                    ),
                                  ],
                                ],
                              )
                            : Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    AppIcons.error_outline,
                                    color: Color(0xFFFFB74D),
                                    size: 36,
                                  ),
                                  const SizedBox(height: Sp.x4),
                                  Text(
                                    title.isEmpty
                                        ? '自动寻源失败'
                                        : '《$title》未找到可播放线路',
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      color: _fgPrimary,
                                      fontSize: FontSizes.lg,
                                      fontWeight: FontWeights.semibold,
                                      letterSpacing: 0,
                                    ),
                                  ),
                                  const SizedBox(height: Sp.x2),
                                  Text(
                                    failure?.failureReason ??
                                        '暂无可用线路，可重新寻源或手动选择来源',
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      color: _fgSecondary,
                                      fontSize: FontSizes.sm,
                                      letterSpacing: 0,
                                    ),
                                  ),
                                  if (attempts.isNotEmpty) ...[
                                    const SizedBox(height: Sp.x3),
                                    for (final attempt in attempts.take(3))
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          bottom: 2,
                                        ),
                                        child: Text(
                                          '${attempt.providerName}：${attempt.reason}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: _fgSecondary.withValues(
                                              alpha: 0.76,
                                            ),
                                            fontSize: FontSizes.cap,
                                            letterSpacing: 0,
                                          ),
                                        ),
                                      ),
                                  ],
                                  const SizedBox(height: Sp.x6),
                                  Wrap(
                                    spacing: Sp.x3,
                                    runSpacing: Sp.x2,
                                    alignment: WrapAlignment.center,
                                    children: [
                                      ui.FilledButton(
                                        onPressed: () =>
                                            _startResolve(bypassSearchCache: true),
                                        child: const Text('重新寻源'),
                                      ),
                                      ui.OutlinedButton(
                                        onPressed: _openManualSwitch,
                                        child: const Text('手动选源'),
                                      ),
                                      ui.TextButton(
                                        onPressed: _cancelAndPop,
                                        child: const Text('返回'),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                      ),
                    ),
                  ),
                ),
                if (_loading)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      Sp.x5,
                      Sp.x2,
                      Sp.x5,
                      Sp.x4,
                    ),
                    child: Container(
                      height: 3,
                      decoration: BoxDecoration(
                        color: _fgPrimary.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

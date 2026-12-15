import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../core/disk_cache.dart';
import '../../core/ffi.dart';
import '../../core/source_health.dart';
import '../../core/sourin_api.dart';
import '../player/episode_line_selection.dart';

typedef _Scope = ({
  int generation,
  SourceConfigurationToken? config,
  String provider,
  String contentId,
});
typedef _Key = ({_Scope scope, String flag, String episodeId});
typedef LineQualityReading = ({int height, bool declared, int latencyMs});
typedef _Entry = ({
  LineQualityReading? reading,
  bool decoded,
  DateTime expires,
});

_Scope _scope(String provider, String contentId) => (
  generation: DiskCache.dataDirGeneration,
  config: SourceHealthStore.instance.captureConfiguration(provider),
  provider: provider,
  contentId: contentId,
);

class LineQualitySnapshot {
  const LineQualitySnapshot(this.readings);
  final Map<String, LineQualityReading> readings;

  String? label(String flag) {
    final value = readings[flag];
    if (value == null) return null;
    final size = switch (value.height) {
      2160 => '4K',
      1440 => '2K',
      final height => '${height}P',
    };
    return value.declared ? '最高 $size' : size;
  }

  List<T> sorted<T>(Iterable<T> items, String Function(T) flagOf) {
    final indexed = items.indexed.toList();
    indexed.sort((a, b) {
      final left = readings[flagOf(a.$2)];
      final right = readings[flagOf(b.$2)];
      final size = (right?.height ?? 0).compareTo(left?.height ?? 0);
      if (size != 0) return size;
      final latency = (left?.latencyMs ?? 0).compareTo(right?.latencyMs ?? 0);
      return latency != 0 ? latency : a.$1.compareTo(b.$1);
    });
    return [for (final item in indexed) item.$2];
  }
}

class _LineCache extends ChangeNotifier {
  final _entries = <_Key, _Entry>{};
  final _pending = <_Key>{};

  _Entry? _get(_Key key) {
    final value = _entries[key];
    if (value == null || !value.expires.isAfter(DateTime.now())) return null;
    return value;
  }

  void _put(_Key key, LineQualityReading? reading, {required bool decoded}) {
    _entries.remove(key);
    if (_entries.length >= 512) _entries.remove(_entries.keys.first);
    final ttl = reading == null
        ? const Duration(seconds: 30)
        : const Duration(minutes: 10);
    _entries[key] = (
      reading: reading,
      decoded: decoded,
      expires: DateTime.now().add(ttl),
    );
  }

  void recordDecoded(_Key key, int height) {
    final prior = _get(key);
    if (prior?.decoded == true && prior?.reading?.height == height) return;
    _put(key, (
      height: height,
      declared: false,
      latencyMs: prior?.reading?.latencyMs ?? 0x7fffffff,
    ), decoded: true);
    notifyListeners();
  }

  LineQualitySnapshot snapshot(List<_Key> keys) => LineQualitySnapshot({
    for (final key in keys)
      if (_get(key)?.reading case final value?) key.flag: value,
  });

  Future<void> request(List<_Key> keys) async {
    if (keys.length < 2 || !SourinCore.isLoaded) return;
    final scope = keys.first.scope;
    final batch = keys
        .where((key) => _get(key) == null && _pending.add(key))
        .toList();
    if (batch.isEmpty) return;
    Map<String, LineQualityReading> results;
    try {
      results = await SourinApi.probeLineQualities(
        scope.provider,
        scope.contentId,
        {for (final key in batch) key.flag: key.episodeId},
      );
    } on SourinCoreException {
      results = const {};
    } on StateError {
      return;
    } finally {
      _pending.removeAll(batch);
    }
    if (scope != _scope(scope.provider, scope.contentId)) return;
    for (final key in batch) {
      final previous = _get(key);
      final result = results[key.flag];
      if (previous?.decoded == true) {
        if (result != null) {
          _put(key, (
            height: previous!.reading!.height,
            declared: false,
            latencyMs: result.latencyMs,
          ), decoded: true);
        }
      } else {
        _put(key, result, decoded: false);
      }
    }
    notifyListeners();
  }
}

class LineQualityBuilder extends StatefulWidget {
  const LineQualityBuilder({
    super.key,
    required this.provider,
    required this.contentId,
    required this.episodes,
    required this.current,
    required this.builder,
  });

  final String provider;
  final String contentId;
  final List<Episode> episodes;
  final Episode? current;
  final Widget Function(BuildContext, LineQualitySnapshot) builder;

  static final _cache = _LineCache();

  static void recordDecoded({
    required String provider,
    required String contentId,
    required Episode episode,
    required int height,
  }) {
    final flag = episode.flag?.trim() ?? '';
    if (height <= 0 ||
        flag.isEmpty ||
        episode.id.isEmpty ||
        provider.isEmpty ||
        contentId.isEmpty) {
      return;
    }
    _cache.recordDecoded((
      scope: _scope(provider, contentId),
      flag: flag,
      episodeId: episode.id,
    ), height);
  }

  @override
  State<LineQualityBuilder> createState() => _LineQualityBuilderState();
}

class _LineQualityBuilderState extends State<LineQualityBuilder> {
  static final _featureTitle = RegExp(
    r'^(?:正片|电影|蓝光|超清|高清|国语|粤语|中字|中英双字|原声|HD|BD|SD|4K|2160P|1080P|720P)+$',
    caseSensitive: false,
  );

  late _Scope _identity;
  List<_Key> _keys = const [];

  @override
  void initState() {
    super.initState();
    _refresh();
    SourceHealthStore.instance.addListener(_onConfiguration);
  }

  void _onConfiguration() {
    if (_identity != _scope(widget.provider, widget.contentId)) {
      setState(_refresh);
    }
  }

  @override
  void didUpdateWidget(LineQualityBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.current != oldWidget.current ||
        widget.episodes != oldWidget.episodes ||
        _identity != _scope(widget.provider, widget.contentId)) {
      _refresh();
    }
  }

  void _refresh() {
    _identity = _scope(widget.provider, widget.contentId);
    _keys = [];
    final current = widget.current;
    if (current == null ||
        current.id.isEmpty ||
        widget.contentId.isEmpty ||
        widget.provider.isEmpty) {
      return;
    }
    final groups = <String, List<Episode>>{};
    for (final episode in widget.episodes) {
      final flag = episode.flag?.trim() ?? '';
      if (flag.isNotEmpty && episode.id.isNotEmpty) {
        (groups[flag] ??= []).add(episode);
      }
    }
    if (groups.length < 2) return;
    final currentLine = groups[current.flag];
    if (currentLine == null || !currentLine.any((e) => e.id == current.id)) {
      return;
    }
    final feature =
        currentLine.length == 1 && _featureTitle.hasMatch(current.title.trim());
    for (final group in groups.entries) {
      final line = group.value;
      final episode = group.key == current.flag
          ? current
          : feature &&
                line.length == 1 &&
                _featureTitle.hasMatch(line.single.title.trim())
          ? line.single
          : matchingEpisodeOnLine(current, line);
      if (episode != null) {
        _keys.add((scope: _identity, flag: group.key, episodeId: episode.id));
      }
    }
    unawaited(LineQualityBuilder._cache.request(_keys));
  }

  @override
  void dispose() {
    SourceHealthStore.instance.removeListener(_onConfiguration);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: LineQualityBuilder._cache,
    builder: (context, _) =>
        widget.builder(context, LineQualityBuilder._cache.snapshot(_keys)),
  );
}

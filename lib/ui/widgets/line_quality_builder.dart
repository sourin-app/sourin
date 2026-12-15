import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../core/disk_cache.dart';
import '../../core/ffi.dart';
import '../../core/source_health.dart';
import '../../core/source_origin_display.dart';
import '../../core/sourin_api.dart';
import '../player/episode_line_selection.dart';

typedef _Scope = ({
  int generation,
  SourceConfigurationToken? config,
  String provider,
  String contentId,
});
typedef _Key = ({_Scope scope, String flag, String episodeId});
typedef LineQualityReading = ({
  int height,
  bool declared,
  int latencyMs,
  bool failed,
});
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

  LineQualityReading? readingOf(String flag) =>
      readings[flag] ?? readings[flag.trim()];

  bool isFailed(String flag) => readingOf(flag)?.failed == true;

  bool get hasMeasuredHeight =>
      readings.values.any((r) => !r.failed && r.height > 0);

  String? label(String flag) {
    final value = readingOf(flag);
    if (value == null) return null;
    if (value.failed) return '无效';
    final size = qualitySizeLabel(value.height);
    if (size == null) return null;
    return value.declared ? '最高 $size' : size;
  }

  List<T> sorted<T>(Iterable<T> items, String Function(T) flagOf) {
    final indexed = items.indexed.toList();
    indexed.sort((a, b) {
      final left = readingOf(flagOf(a.$2));
      final right = readingOf(flagOf(b.$2));
      final leftFailed = left?.failed == true;
      final rightFailed = right?.failed == true;
      if (leftFailed != rightFailed) {
        return leftFailed ? 1 : -1;
      }
      final leftHeight = leftFailed ? 0 : (left?.height ?? 0);
      final rightHeight = rightFailed ? 0 : (right?.height ?? 0);
      final tierCmp = qualityTierForHeight(
        rightHeight,
      ).compareTo(qualityTierForHeight(leftHeight));
      if (tierCmp != 0) return tierCmp;
      final size = rightHeight.compareTo(leftHeight);
      if (size != 0) return size;
      final leftLat = left?.latencyMs ?? 0x7fffffff;
      final rightLat = right?.latencyMs ?? 0x7fffffff;
      final latency = leftLat.compareTo(rightLat);
      return latency != 0 ? latency : a.$1.compareTo(b.$1);
    });
    return [for (final item in indexed) item.$2];
  }
}

class _LineCache extends ChangeNotifier {
  final _entries = <_Key, _Entry>{};
  final _inFlight = <_Key, Future<void>>{};

  void clear() {
    _entries.clear();
    _inFlight.clear();
  }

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
    if (prior?.decoded == true &&
        prior?.reading?.failed == false &&
        prior?.reading?.height == height) {
      return;
    }
    _put(key, (
      height: height,
      declared: false,
      latencyMs: prior?.reading?.latencyMs ?? 0x7fffffff,
      failed: false,
    ), decoded: true);
    notifyListeners();
  }

  void recordFailed(_Key key) {
    final prior = _get(key);
    if (prior?.decoded == true && prior?.reading?.failed == true) return;
    _put(key, (
      height: 0,
      declared: false,
      latencyMs: prior?.reading?.latencyMs ?? 0x7fffffff,
      failed: true,
    ), decoded: true);
    notifyListeners();
  }

  LineQualitySnapshot snapshot(List<_Key> keys) => LineQualitySnapshot({
    for (final key in keys)
      if (_get(key)?.reading case final value?) key.flag: value,
  });

  Future<void> request(List<_Key> keys) async {
    final runner = LineQualityBuilder.debugProbeRunner;
    if (keys.isEmpty || (runner == null && !SourinCore.isLoaded)) return;
    final scope = keys.first.scope;
    final existingInFlight = <Future<void>>[];
    final batch = <_Key>[];
    for (final key in keys) {
      if (_get(key) != null) continue;
      final pending = _inFlight[key];
      if (pending != null) {
        existingInFlight.add(pending);
      } else {
        batch.add(key);
      }
    }
    if (batch.isNotEmpty) {
      final completer = Completer<void>();
      for (final key in batch) {
        _inFlight[key] = completer.future;
      }
      Map<String, LineQualityReading>? results;
      try {
        results = await (runner ?? SourinApi.probeLineQualities)(
          scope.provider,
          scope.contentId,
          {for (final key in batch) key.flag: key.episodeId},
        );
      } on SourinCoreException {
        results = const {};
      } on StateError {
        results = null;
      } catch (_) {
        results = const {};
      } finally {
        for (final key in batch) {
          if (identical(_inFlight[key], completer.future)) {
            _inFlight.remove(key);
          }
        }
        if (!completer.isCompleted) completer.complete();
      }
      if (results != null && scope == _scope(scope.provider, scope.contentId)) {
        for (final key in batch) {
          final previous = _get(key);
          final result = results[key.flag];
          if (previous?.decoded == true) {
            if (previous!.reading?.failed == true) continue;
            if (result != null && !result.failed) {
              _put(key, (
                height: previous.reading!.height,
                declared: false,
                latencyMs: result.latencyMs,
                failed: false,
              ), decoded: true);
            }
          } else {
            _put(key, result, decoded: false);
          }
        }
        notifyListeners();
      }
    }
    if (existingInFlight.isNotEmpty) {
      await Future.wait(existingInFlight);
    }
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
    this.extraLineEpisodes,
    this.onSnapshot,
  });

  final String provider;
  final String contentId;
  final List<Episode> episodes;
  final Episode? current;
  final Map<String, List<Episode>>? extraLineEpisodes;
  final void Function(LineQualitySnapshot snapshot)? onSnapshot;
  final Widget Function(BuildContext, LineQualitySnapshot) builder;

  @visibleForTesting
  static Future<Map<String, LineQualityReading>> Function(
    String provider,
    String contentId,
    Map<String, String> lines,
  )?
  debugProbeRunner;

  @visibleForTesting
  static void debugClearCache() => _cache.clear();

  static final _cache = _LineCache();

  static final _featureTitle = RegExp(
    r'^(?:正片|电影|全\s*1\s*集|第\s*1\s*集|蓝光|超清|高清|标清|原画|国语|粤语|英语|中字|中英双字|双语|原声|无删减|加长版|导演剪辑版|HD|BD|SD|4K|2K|2160P|1440P|1080P|720P)(?:[\s._-]*(?:正片|电影|全\s*1\s*集|第\s*1\s*集|蓝光|超清|高清|标清|原画|国语|粤语|英语|中字|中英双字|双语|原声|无删减|加长版|导演剪辑版|HD|BD|SD|4K|2K|2160P|1440P|1080P|720P))*$',
    caseSensitive: false,
  );

  static Map<String, Episode> sameEpisodeByLine({
    required List<Episode> episodes,
    required Episode current,
    Map<String, List<Episode>>? extraLineEpisodes,
  }) {
    if (current.id.isEmpty) return const {};
    final groups = <String, List<Episode>>{};
    final seenIdsByFlag = <String, Set<String>>{};

    void addEpisode(String rawFlag, Episode episode) {
      final flag = rawFlag.trim();
      if (flag.isEmpty || episode.id.isEmpty) return;
      final seen = seenIdsByFlag.putIfAbsent(flag, () => <String>{});
      if (seen.add(episode.id)) {
        (groups[flag] ??= []).add(episode);
      }
    }

    for (final episode in episodes) {
      addEpisode(episode.flag ?? '', episode);
    }
    if (extraLineEpisodes != null) {
      for (final entry in extraLineEpisodes.entries) {
        for (final episode in entry.value) {
          addEpisode(entry.key, episode);
        }
      }
    }
    if (groups.isEmpty) return const {};

    var currentFlag = current.flag?.trim() ?? '';
    var currentLine = currentFlag.isEmpty ? null : groups[currentFlag];
    if (currentLine == null || !currentLine.any((e) => e.id == current.id)) {
      currentLine = null;
      currentFlag = '';
      for (final entry in groups.entries) {
        if (entry.value.any((e) => e.id == current.id)) {
          currentFlag = entry.key;
          currentLine = entry.value;
          break;
        }
      }
    }
    if (currentLine == null) return const {};

    final feature =
        currentLine.length == 1 && _featureTitle.hasMatch(current.title.trim());
    final matched = <String, Episode>{};
    for (final group in groups.entries) {
      final line = group.value;
      final episode = group.key == currentFlag
          ? current
          : feature &&
                line.length == 1 &&
                _featureTitle.hasMatch(line.single.title.trim())
          ? line.single
          : matchingEpisodeOnLine(current, line);
      if (episode != null) {
        matched[group.key] = episode;
      }
    }
    return matched;
  }

  static List<_Key> _collectKeys({
    required _Scope scope,
    required List<Episode> episodes,
    required Episode? current,
    Map<String, List<Episode>>? extraLineEpisodes,
  }) {
    if (current == null ||
        current.id.isEmpty ||
        scope.contentId.isEmpty ||
        scope.provider.isEmpty) {
      return const [];
    }
    final matched = sameEpisodeByLine(
      episodes: episodes,
      current: current,
      extraLineEpisodes: extraLineEpisodes,
    );
    if (matched.isEmpty) return const [];
    return [
      for (final entry in matched.entries)
        (scope: scope, flag: entry.key, episodeId: entry.value.id),
    ];
  }

  static Future<LineQualitySnapshot> probeSameEpisode({
    required String provider,
    required String contentId,
    required List<Episode> episodes,
    required Episode current,
    Map<String, List<Episode>>? extraLineEpisodes,
    Duration? timeout,
  }) async {
    final scope = _scope(provider, contentId);
    final keys = _collectKeys(
      scope: scope,
      episodes: episodes,
      current: current,
      extraLineEpisodes: extraLineEpisodes,
    );
    if (keys.isEmpty) return const LineQualitySnapshot({});
    final future = _cache.request(keys);
    if (timeout != null) {
      try {
        await future.timeout(timeout);
      } on TimeoutException {
        // Return any readings already cached before timeout.
      }
    } else {
      await future;
    }
    return _cache.snapshot(keys);
  }

  static void recordDecoded({
    required String provider,
    required String contentId,
    required Episode episode,
    required int height,
    int? width,
  }) {
    final flag = episode.flag?.trim() ?? '';
    if (height <= 0 ||
        flag.isEmpty ||
        episode.id.isEmpty ||
        provider.isEmpty ||
        contentId.isEmpty) {
      return;
    }
    final normalizedHeight = normalizeVideoHeight(
      width: width ?? 0,
      height: height,
    );
    if (normalizedHeight <= 0) return;
    _cache.recordDecoded((
      scope: _scope(provider, contentId),
      flag: flag,
      episodeId: episode.id,
    ), normalizedHeight);
  }

  static void recordFailed({
    required String provider,
    required String contentId,
    required Episode episode,
  }) {
    final flag = episode.flag?.trim() ?? '';
    if (flag.isEmpty ||
        episode.id.isEmpty ||
        provider.isEmpty ||
        contentId.isEmpty) {
      return;
    }
    _cache.recordFailed((
      scope: _scope(provider, contentId),
      flag: flag,
      episodeId: episode.id,
    ));
  }

  @override
  State<LineQualityBuilder> createState() => _LineQualityBuilderState();
}

class _LineQualityBuilderState extends State<LineQualityBuilder> {
  late _Scope _identity;
  List<_Key> _keys = const [];
  String _lastNotifiedSignature = '';

  static bool _keysEqual(List<_Key> a, List<_Key> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static String _snapshotSignature(LineQualitySnapshot snapshot) {
    final keys = snapshot.readings.keys.toList()..sort();
    return [
      for (final k in keys)
        '$k:${snapshot.readings[k]!.height}:${snapshot.readings[k]!.declared}:${snapshot.readings[k]!.latencyMs}:${snapshot.readings[k]!.failed}',
    ].join('|');
  }

  @override
  void initState() {
    super.initState();
    _identity = _scope(widget.provider, widget.contentId);
    _refresh(force: true);
    LineQualityBuilder._cache.addListener(_onCacheChanged);
    SourceHealthStore.instance.addListener(_onConfiguration);
  }

  void _onConfiguration() {
    if (_identity != _scope(widget.provider, widget.contentId)) {
      setState(() => _refresh(force: true));
    }
  }

  void _onCacheChanged() {
    if (!mounted) return;
    _notifySnapshotIfChanged(postFrame: false);
  }

  void _notifySnapshotIfChanged({required bool postFrame}) {
    final callback = widget.onSnapshot;
    if (callback == null || _keys.isEmpty) return;
    final snapshot = LineQualityBuilder._cache.snapshot(_keys);
    if (snapshot.readings.isEmpty) return;
    final signature = _snapshotSignature(snapshot);
    if (signature == _lastNotifiedSignature) return;
    _lastNotifiedSignature = signature;
    if (postFrame) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        widget.onSnapshot?.call(LineQualityBuilder._cache.snapshot(_keys));
      });
    } else {
      callback(snapshot);
    }
  }

  @override
  void didUpdateWidget(LineQualityBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.current != oldWidget.current ||
        widget.episodes != oldWidget.episodes ||
        widget.extraLineEpisodes != oldWidget.extraLineEpisodes ||
        _identity != _scope(widget.provider, widget.contentId)) {
      _refresh();
    }
  }

  void _refresh({bool force = false}) {
    final nextIdentity = _scope(widget.provider, widget.contentId);
    final computedKeys = LineQualityBuilder._collectKeys(
      scope: nextIdentity,
      episodes: widget.episodes,
      current: widget.current,
      extraLineEpisodes: widget.extraLineEpisodes,
    );
    if (!force && _identity == nextIdentity && _keysEqual(_keys, computedKeys)) {
      return;
    }
    _identity = nextIdentity;
    _keys = computedKeys;
    _lastNotifiedSignature = '';
    if (_keys.isNotEmpty) {
      unawaited(LineQualityBuilder._cache.request(_keys));
      _notifySnapshotIfChanged(postFrame: true);
    }
  }

  @override
  void dispose() {
    LineQualityBuilder._cache.removeListener(_onCacheChanged);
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

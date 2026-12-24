import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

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

const String kLineQualityDiskCacheName = 'line-quality-cache-v1.json';
const Duration kLineQualityDiskTtl = Duration(hours: 24);
const int kLineQualityDiskMaxEntries = 512;

typedef _DiskQualityRecord = ({
  int height,
  bool declared,
  int latencyMs,
  bool decoded,
  int savedAtMs,
});

class LineQualitySnapshot {
  const LineQualitySnapshot(
    this.readings, {
    this.decodedFlags = const <String>{},
  });
  final Map<String, LineQualityReading> readings;
  final Set<String> decodedFlags;

  LineQualityReading? readingOf(String flag) =>
      readings[flag] ?? readings[flag.trim()];

  bool isFailed(String flag) => readingOf(flag)?.failed == true;

  bool isDecoded(String flag) =>
      decodedFlags.contains(flag) || decodedFlags.contains(flag.trim());

  bool isProbedFailureOnly(String flag) => isFailed(flag) && !isDecoded(flag);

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
  final _diskEntries = <String, _DiskQualityRecord>{};
  int _diskLoadedGeneration = -1;
  Future<void>? _diskLoadFuture;
  Future<void>? _diskWriteChain;

  // 集标识可能是带签名的地址；磁盘只保存配置和播放身份的摘要。
  static String _diskKeyOf(_Key key) => sha256.convert(utf8.encode(jsonEncode([
    key.scope.config?.configTag,
    key.scope.provider,
    key.scope.contentId,
    key.flag,
    key.episodeId,
  ]))).toString();

  void clear({bool resetDiskLoadState = false}) {
    _entries.clear();
    _inFlight.clear();
    _writeRevision++;
    _diskEntries.clear();
    _diskLoadFuture = null;
    _diskLoadedGeneration = resetDiskLoadState
        ? -1
        : DiskCache.dataDirGeneration;
  }

  Future<void> _ensureDiskLoaded() {
    final currentGen = DiskCache.dataDirGeneration;
    if (_diskLoadedGeneration == currentGen) {
      return _diskLoadFuture ?? Future<void>.value();
    }
    _diskEntries.clear();
    _diskLoadedGeneration = currentGen;
    final future = _loadFromDisk(currentGen);
    _diskLoadFuture = future;
    return future;
  }

  Future<void> _loadFromDisk(int expectedGeneration) async {
    final cached = await DiskCache.read(kLineQualityDiskCacheName);
    if (_diskLoadedGeneration != expectedGeneration ||
        DiskCache.dataDirGeneration != expectedGeneration) {
      return;
    }
    if (cached == null || cached.data is! Map) return;
    final rawMap = cached.data as Map;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final maxAgeMs = kLineQualityDiskTtl.inMilliseconds;
    var loadedAny = false;
    for (final entry in rawMap.entries) {
      final k = entry.key.toString();
      final v = entry.value;
      if (k.length != 64 || v is! Map || _diskEntries.containsKey(k)) continue;
      final height = v['h'];
      final savedAtMs = v['ts'];
      final latencyMs = v['lat'];
      if (height is! int || height <= 0 || latencyMs is! int || latencyMs < 0 ||
          savedAtMs is! int || savedAtMs > nowMs || nowMs - savedAtMs >= maxAgeMs) {
        continue;
      }
      final declared = v['d'] == true;
      final decoded = v['dec'] == true;
      _diskEntries[k] = (
        height: height,
        declared: declared,
        latencyMs: latencyMs,
        decoded: decoded,
        savedAtMs: savedAtMs,
      );
      loadedAny = true;
    }
    while (_diskEntries.length > kLineQualityDiskMaxEntries) {
      _diskEntries.remove(_diskEntries.keys.first);
    }
    if (loadedAny) {
      notifyListeners();
    }
  }

  int _writeRevision = 0;

  void _scheduleDiskWrite() {
    if (!DiskCache.ready) return;
    final generation = DiskCache.dataDirGeneration;
    final revision = ++_writeRevision;
    final loaded = _ensureDiskLoaded();
    final prev = _diskWriteChain ?? Future<void>.value();
    _diskWriteChain = prev.then((_) async {
      await loaded;
      if (generation != DiskCache.dataDirGeneration || revision != _writeRevision) return;
      final cutoff = DateTime.now().subtract(kLineQualityDiskTtl).millisecondsSinceEpoch;
      _diskEntries.removeWhere((_, rec) => rec.savedAtMs <= cutoff);
      while (_diskEntries.length > kLineQualityDiskMaxEntries) {
        _diskEntries.remove(_diskEntries.keys.first);
      }
      await DiskCache.write(kLineQualityDiskCacheName, {
        for (final e in _diskEntries.entries)
          e.key: {
            'h': e.value.height,
            'd': e.value.declared,
            'lat': e.value.latencyMs,
            'dec': e.value.decoded,
            'ts': e.value.savedAtMs,
          },
      });
    });
  }

  Future<void> flushDisk() => _diskWriteChain ?? Future<void>.value();

  void _persistValidReading(
    _Key key,
    LineQualityReading reading, {
    required bool decoded,
  }) {
    if (!DiskCache.ready || reading.failed || reading.height <= 0) return;
    unawaited(_ensureDiskLoaded());
    final dk = _diskKeyOf(key);
    _diskEntries.remove(dk);
    _diskEntries[dk] = (
      height: reading.height,
      declared: reading.declared,
      latencyMs: reading.latencyMs,
      decoded: decoded,
      savedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _scheduleDiskWrite();
  }

  _Entry? _get(_Key key) {
    final now = DateTime.now();
    final value = _entries[key];
    if (value != null && value.expires.isAfter(now)) {
      return value;
    }
    if (_diskLoadedGeneration != key.scope.generation ||
        key.scope.generation != DiskCache.dataDirGeneration || _diskEntries.isEmpty) {
      return null;
    }
    final dk = _diskKeyOf(key);
    final disk = _diskEntries[dk];
    if (disk != null) {
      if (now.millisecondsSinceEpoch - disk.savedAtMs <=
          kLineQualityDiskTtl.inMilliseconds) {
        final restored = (
          reading: (
            height: disk.height,
            declared: disk.declared,
            latencyMs: disk.latencyMs,
            failed: false,
          ),
          decoded: disk.decoded,
          expires: DateTime.fromMillisecondsSinceEpoch(
            disk.savedAtMs + kLineQualityDiskTtl.inMilliseconds,
          ),
        );
        _entries[key] = restored;
        return restored;
      }
      _diskEntries.remove(dk);
    }
    return null;
  }

  void _put(_Key key, LineQualityReading? reading, {required bool decoded}) {
    _entries.remove(key);
    if (_entries.length >= 512) _entries.remove(_entries.keys.first);
    final isValid = reading != null && !reading.failed && reading.height > 0;
    final ttl = reading == null
        ? const Duration(seconds: 30)
        : (isValid ? kLineQualityDiskTtl : const Duration(minutes: 10));
    _entries[key] = (
      reading: reading,
      decoded: decoded,
      expires: DateTime.now().add(ttl),
    );
    if (isValid) {
      _persistValidReading(key, reading, decoded: decoded);
    }
  }

  void recordDecoded(_Key key, int height) {
    final prior = _get(key);
    final latencyMs = prior?.reading?.latencyMs ?? 0x7fffffff;
    var changed = !(prior?.decoded == true &&
        prior?.reading?.failed == false &&
        prior?.reading?.height == height);
    final updatedReading = (
      height: height,
      declared: false,
      latencyMs: latencyMs,
      failed: false,
    );
    if (changed) {
      _put(key, updatedReading, decoded: true);
    }
    // 同一作品同一线路下，若其它集此前被后台探测或暂时错误标为 failed，实播成功后同步清除失败态。
    final siblingKeys = _entries.keys
        .where(
          (k) =>
              k.scope == key.scope &&
              k.flag == key.flag &&
              k.episodeId != key.episodeId,
        )
        .toList(growable: false);
    for (final sibling in siblingKeys) {
      final entry = _entries[sibling];
      if (entry?.reading?.failed == true && !entry!.decoded) {
        _entries.remove(sibling);
        _diskEntries.remove(_diskKeyOf(sibling));
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
    }
  }

  void recordFailed(_Key key) {
    final prior = _get(key);
    if (prior?.decoded == true && prior?.reading?.failed == true) return;
    if (DiskCache.ready) {
      final loaded = _ensureDiskLoaded();
      final dk = _diskKeyOf(key);
      _diskEntries.remove(dk);
      // 冷启动时播放失败可能早于磁盘回读，不能再将旧成功记录写回。
      unawaited(loaded.then((_) {
        if (key.scope.generation != DiskCache.dataDirGeneration ||
            _entries[key]?.reading?.failed != true) {
          return;
        }
        _diskEntries.remove(dk);
        _scheduleDiskWrite();
      }));
    }
    _put(key, (
      height: 0,
      declared: false,
      latencyMs: prior?.reading?.latencyMs ?? 0x7fffffff,
      failed: true,
    ), decoded: true);
    notifyListeners();
  }

  void clearFailed(_Key key) {
    final existing = _entries[key];
    if (existing?.reading?.failed != true) return;
    _entries.remove(key);
    notifyListeners();
  }

  LineQualitySnapshot snapshot(List<_Key> keys) {
    final readings = <String, LineQualityReading>{};
    final decodedFlags = <String>{};
    for (final key in keys) {
      final entry = _get(key);
      final value = entry?.reading;
      if (value != null) {
        readings[key.flag] = value;
        if (entry!.decoded) {
          decodedFlags.add(key.flag);
        }
      }
    }
    return LineQualitySnapshot(readings, decodedFlags: decodedFlags);
  }

  Future<void> request(List<_Key> keys) async {
    if (keys.isEmpty) return;
    if (DiskCache.ready) await _ensureDiskLoaded();
    final runner = LineQualityBuilder.debugProbeRunner;
    if (runner == null && !SourinCore.isLoaded) return;
    final scope = keys.first.scope;
    if (scope != _scope(scope.provider, scope.contentId)) return;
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

  @visibleForTesting
  static void debugSimulateColdRestart() =>
      _cache.clear(resetDiskLoadState: true);

  @visibleForTesting
  static Future<void> debugFlushDiskCache() => _cache.flushDisk();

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

  static Future<LineQualitySnapshot> probeExplicitLines({
    required String provider,
    required String contentId,
    required Map<String, String> episodeIdsByFlag,
    Duration? timeout,
  }) async {
    final scope = _scope(provider, contentId);
    final keys = <_Key>[
      for (final entry in episodeIdsByFlag.entries)
        if (entry.key.trim().isNotEmpty && entry.value.trim().isNotEmpty)
          (scope: scope, flag: entry.key.trim(), episodeId: entry.value.trim()),
    ];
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
    String? lineCode,
  }) {
    final epFlag = episode.flag?.trim() ?? '';
    final extraCode = lineCode?.trim() ?? '';
    final primaryFlag = epFlag.isNotEmpty ? epFlag : extraCode;
    if (height <= 0 ||
        primaryFlag.isEmpty ||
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
    final scope = _scope(provider, contentId);
    _cache.recordDecoded((
      scope: scope,
      flag: primaryFlag,
      episodeId: episode.id,
    ), normalizedHeight);
    if (extraCode.isNotEmpty && extraCode != primaryFlag) {
      _cache.recordDecoded((
        scope: scope,
        flag: extraCode,
        episodeId: episode.id,
      ), normalizedHeight);
    }
    EntryQualityCache.recordMeasured(
      provider,
      contentId,
      height: normalizedHeight,
      width: width ?? 0,
      bestLineCode: primaryFlag,
    );
    final availKey = SourceQualityCache.availabilityKeyForProvider(
      provider,
      contentId,
    );
    SourceQualityCache.recordMeasuredHeight(
      availKey,
      height: normalizedHeight,
      width: width ?? 0,
    );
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

  /// 撤销因本机代理/VPN 拦截或瞬时超时误记的「无效」状态；不影响已测得的清晰度数据。
  static void clearFailed({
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
    _cache.clearFailed((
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
        '$k:${snapshot.readings[k]!.height}:${snapshot.readings[k]!.declared}:${snapshot.readings[k]!.latencyMs}:${snapshot.readings[k]!.failed}:${snapshot.isDecoded(k)}',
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

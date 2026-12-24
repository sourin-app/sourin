import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'disk_cache.dart';
import 'ffi.dart'
    show SourinCoreException, HealthLease, withHealthLeaseObserver;

/// Independent operation outcomes: a failed episode does not disable a source.
enum SourceOperation {
  home('首页'),
  categories('分类目录'),
  list('分类内容'),
  rank('排行榜'),
  detail('详情'),
  sources('播放线路'),
  episodes('剧集列表'),
  resolve('播放地址解析'),
  search('搜索');

  const SourceOperation(this.label);
  final String label;
}

/// Only protocol facts and a bounded reason are persisted, never raw errors,
/// request URLs, headers, keywords, or episode identifiers.
@immutable
class SourceFailure {
  const SourceFailure({
    this.httpStatus,
    this.businessCode,
    this.kind = 'other',
  });

  final int? httpStatus;
  final String? businessCode;
  final String kind;

  String get safeSummary {
    if (httpStatus != null) return '源请求返回 HTTP $httpStatus';
    if (businessCode != null) return '源返回错误码 $businessCode';
    return switch (kind) {
      'timeout' => '请求超时，可重试或检查网络',
      'network' => '本次网络请求未完成',
      'parse' => '源返回的数据格式无法解析，可重试或更新源配置',
      'unauthorized' => '本次请求需要验证身份',
      'not_found' => '本次请求的内容未找到',
      'unsupported' => '当前操作暂不受支持',
      'no_playable' => '本次未返回可播放地址',
      'source_changed' => '内容源配置已更新，请重试',
      _ => '本次请求未完成，可重试或查看源配置',
    };
  }

  static const _allowedKinds = {
    'timeout',
    'network',
    'parse',
    'unauthorized',
    'not_found',
    'unsupported',
    'no_playable',
    'source_changed',
    'other',
  };

  factory SourceFailure.fromError(Object error) {
    final raw = error is SourinCoreException ? error.message : error.toString();
    // Query parameters and credential/header text are not response facts.
    final facts = raw
        .replaceAll(RegExp(r'(?:https?|rtmps?|rtsps?)://[^\s<>]+', caseSensitive: false), '')
        .replaceAll(
          RegExp(
            r'\b(?:authorization|cookie|set-cookie|x-api-key)\s*[:=][^\r\n]*',
            caseSensitive: false,
          ),
          '',
        );
    final http = RegExp(
      r'\bHTTP(?:/\d(?:\.\d)?)?\s*[:=：]?\s*([45]\d{2})\b',
      caseSensitive: false,
    ).firstMatch(facts);
    final code = error is SourinCoreException
        ? RegExp(
            r'(?:^|[\s{(（,;；，])["\x27]?code["\x27]?\s*[:=：]\s*["\x27]?(-?\d{1,12})(?=["\x27})）\s,;；，]|$)',
            caseSensitive: false,
          ).firstMatch(facts)
        : null;
    final candidate = error is TimeoutException
        ? 'timeout'
        : error is SourinCoreException
        ? error.kind
        : 'other';
    return SourceFailure(
      httpStatus: int.tryParse(http?.group(1) ?? ''),
      businessCode: code?.group(1),
      kind: _allowedKinds.contains(candidate) ? candidate : 'other',
    );
  }

  Map<String, Object?> toJson() => {
    if (httpStatus != null) 'httpStatus': httpStatus,
    if (businessCode != null) 'businessCode': businessCode,
    'kind': kind,
  };

  static SourceFailure? fromJson(Object? value) {
    if (value is! Map) return null;
    final status = value['httpStatus'];
    final code = value['businessCode'];
    final kind = value['kind'];
    return SourceFailure(
      httpStatus: status is int && status >= 400 && status < 600
          ? status
          : null,
      businessCode: code is String && RegExp(r'^-?\d{1,12}$').hasMatch(code)
          ? code
          : null,
      kind: kind is String && _allowedKinds.contains(kind) ? kind : 'other',
    );
  }
}

@immutable
class SourceRequestHealth {
  const SourceRequestHealth({
    required this.providerId,
    required this.operation,
    required this.requestKey,
    required this.checkedAt,
    required this.succeeded,
    this.lastSuccessAt,
    this.failure,
    this.configTag,
  });

  final String? configTag;
  final String providerId;
  final SourceOperation operation;
  final String requestKey;
  final DateTime checkedAt;
  final bool succeeded;
  final DateTime? lastSuccessAt;
  final SourceFailure? failure;

  Map<String, Object?> toJson() => {
    'providerId': providerId,
    if (configTag != null) 'configTag': configTag,
    'operation': operation.name,
    'requestKey': requestKey,
    'checkedAt': checkedAt.millisecondsSinceEpoch,
    'succeeded': succeeded,
    if (lastSuccessAt != null)
      'lastSuccessAt': lastSuccessAt!.millisecondsSinceEpoch,
    if (failure != null) 'failure': failure!.toJson(),
  };

  static SourceRequestHealth? fromJson(Object? value) {
    if (value is! Map) return null;
    final provider = value['providerId'];
    final key = value['requestKey'];
    final at = value['checkedAt'];
    final success = value['succeeded'];
    final matches = SourceOperation.values.where(
      (e) => e.name == value['operation'],
    );
    if (provider is! String ||
        provider.isEmpty ||
        provider.length > 256 ||
        key is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(key) ||
        at is! int ||
        at < 0 ||
        success is! bool ||
        matches.isEmpty) {
      return null;
    }
    try {
      final failure = success ? null : SourceFailure.fromJson(value['failure']);
      if (!success && failure == null) return null;
      final last = value['lastSuccessAt'];
      return SourceRequestHealth(
        providerId: provider,
        configTag: HealthLease.validTag(value['configTag'])
            ? value['configTag'] as String
            : null,
        operation: matches.first,
        requestKey: key,
        checkedAt: DateTime.fromMillisecondsSinceEpoch(at),
        succeeded: success,
        lastSuccessAt: last is int && last >= 0
            ? DateTime.fromMillisecondsSinceEpoch(last)
            : null,
        failure: failure,
      );
    } on ArgumentError {
      return null;
    }
  }
}

@immutable
class SourceHealthSnapshot {
  SourceHealthSnapshot(Iterable<SourceRequestHealth> records)
    : requests = List.unmodifiable(
        records.toList()..sort((a, b) => b.checkedAt.compareTo(a.checkedAt)),
      );

  final List<SourceRequestHealth> requests;
  List<SourceRequestHealth> get failures =>
      List.unmodifiable(requests.where((e) => !e.succeeded));
  SourceRequestHealth? get latestRequest => requests.firstOrNull;
  SourceRequestHealth? get latestFailure => failures.firstOrNull;

  /// Minimum gap after a failure before a newer *different-operation* success
  /// suppresses the failure from painting the source card red. Keeps same-batch
  /// concurrent failures (e.g. home list + rank) visible immediately while
  /// preventing stale historical failures from misleading users after recovery.
  static const crossOperationRecoveryWindow = Duration(minutes: 5);

  SourceRequestHealth? get activeFailure {
    final failure = latestFailure;
    if (failure == null) return null;
    final latest = latestRequest;
    if (latest != null &&
        latest.succeeded &&
        latest.operation != failure.operation &&
        latest.checkedAt.difference(failure.checkedAt) >=
            crossOperationRecoveryWindow) {
      return null;
    }
    return failure;
  }

  DateTime? get lastCheckedAt => requests.firstOrNull?.checkedAt;
  DateTime? get lastSuccessAt {
    final times =
        requests.map((e) => e.lastSuccessAt).whereType<DateTime>().toList()
          ..sort((a, b) => b.compareTo(a));
    return times.firstOrNull;
  }
}

/// Uses the existing data-directory/atomic JSON cache rather than another store.
/// Generation checks are per request resource: concurrent categories cannot
/// erase each other's failures and a stale reply cannot replace a newer result.
class SourceConfigurationToken {
  const SourceConfigurationToken._({
    required this.providerId,
    required this.managed,
    required this.configTag,
    required this.retryAllowed,
    required String? directory,
  }) : _directory = directory;

  final String providerId;
  final bool managed;
  final String? configTag;
  final bool retryAllowed;
  final String? _directory;

  bool matchesLease(HealthLease? lease) => managed
      ? lease?.providerId == providerId && lease?.configTag == configTag
      : lease == null;
}

class SourceHealthStore extends ChangeNotifier {
  SourceHealthStore({
    DateTime Function()? clock,
    this.persistDebounce = defaultPersistDebounce,
    Timer Function(Duration, void Function())? timerFactory,
  }) : _clock = clock ?? DateTime.now,
       _timerFactory = timerFactory ?? Zone.root.createTimer;

  static final instance = SourceHealthStore();
  static const fileName = 'source-request-health.json';
  static const _maxRecords = 2048;
  static const staleFailureThreshold = Duration(hours: 24);
  static const defaultPersistDebounce = Duration(milliseconds: 2500);
  final Duration persistDebounce;

  bool isFailureStale(SourceRequestHealth record) =>
      _clock().difference(record.checkedAt) > staleFailureThreshold;

  /// Invalidates health snapshots for all known providers (e.g., after a global
  /// proxy configuration change).
  ///
  /// Defaults to [includeTagged] = `true` so tagged TVBox/CSP failure records
  /// are cleared from memory and filtered out of any pending disk read instead
  /// of reviving after reloading sources.
  Future<void> invalidateAll({bool includeTagged = true}) async {
    final reading = load();
    final directory = _directory;
    _invalidatedAllUntagged = true;
    if (includeTagged) {
      _invalidatedAllTagged = true;
      _globalTaggedEpoch = ++_sequence;
    }
    final ids = <String>{
      ..._records.values.map((r) => r.providerId),
      ..._managed.keys,
      ..._configurations.keys,
    };
    final hadRecords = _records.isNotEmpty;
    for (final id in ids) {
      _configurations.remove(id);
      _configurationInvalidated[id] = ++_sequence;
      _providerEpoch[id] = ++_sequence;
      _invalidatedProviders.add(id);
      if (includeTagged) {
        _providerTaggedEpoch[id] = _globalTaggedEpoch;
        _invalidatedTaggedProviders.add(id);
      }
      if (_managed.containsKey(id) ||
          _records.values.any(
            (r) => r.providerId == id && r.configTag != null,
          )) {
        _managed.putIfAbsent(id, () => null);
        _stale[id] = ++_sequence;
      }
    }
    _configurationSnapshot = Map.unmodifiable(_configurations);
    if (includeTagged) {
      _records.clear();
    } else {
      _records.removeWhere((_, record) => record.configTag == null);
    }
    if (hadRecords || ids.isNotEmpty || _loadFuture != null) {
      _queuePersistence();
    }
    if (hadRecords || ids.isNotEmpty) {
      notifyListeners();
    }
    await reading;
    if (_directory != directory) return;
  }

  /// Clears all persisted and in-memory request records for one provider
  /// (including tagged history), triggered explicitly by the user.
  void clearProvider(String providerId) {
    unawaited(load());
    _providerEpoch[providerId] = ++_sequence;
    _providerTaggedEpoch[providerId] = ++_sequence;
    _invalidatedProviders.add(providerId);
    _invalidatedTaggedProviders.add(providerId);
    final before = _records.length;
    _records.removeWhere((_, record) => record.providerId == providerId);
    if (_records.length != before || _loadFuture != null) {
      _queuePersistence();
    }
    notifyListeners();
  }
  final DateTime Function() _clock;
  final Timer Function(Duration, void Function()) _timerFactory;
  final Map<String, SourceRequestHealth> _records = {};
  final Map<String, int> _issued = {};
  final Set<int> _active = {};
  final Map<int, Map<String, SourceConfigurationToken>> _requestConfigurations =
      {};
  final Map<String, String?> _managed = {};
  final Map<String, int> _stale = {};
  // This read-only request gate is separate from health history and its epochs.
  final Map<String, SourceConfigurationToken> _configurations = {};
  Map<String, SourceConfigurationToken> _configurationSnapshot = const {};
  final Map<String, int> _configurationInvalidated = {};
  int _lastConfigurationReply = 0;
  String? _directory;
  bool _started = false;
  Future<void>? _loadFuture;
  Future<void>? _writes;
  Timer? _persistTimer;
  bool _persistPending = false;
  String? _persistDirectory;
  int _persistDataDirGen = 0;
  int _persistWriteCount = 0;

  @visibleForTesting
  int get debugPersistWriteCount => _persistWriteCount;

  @visibleForTesting
  bool get debugHasPendingPersist => _persistPending || _persistTimer != null;
  final Map<String, int> _providerEpoch = {};
  final Map<String, int> _providerTaggedEpoch = {};
  int _globalTaggedEpoch = 0;
  final Set<String> _invalidatedProviders = {};
  final Set<String> _invalidatedTaggedProviders = {};
  bool _invalidatedAllUntagged = false;
  bool _invalidatedAllTagged = false;
  int _sequence = 0;

  bool _isTaggedTicketInvalidated(String owner, int ticket) {
    if (_globalTaggedEpoch > 0 && ticket < _globalTaggedEpoch) return true;
    final providerTagged = _providerTaggedEpoch[owner] ?? 0;
    return providerTagged > 0 && ticket < providerTagged;
  }

  String _storageKey(String requestKey, String? configTag) =>
      configTag == null ? requestKey : '$configTag:$requestKey';

  SourceHealthSnapshot historySnapshot(String providerId) =>
      SourceHealthSnapshot(
        _records.values.where((e) => e.providerId == providerId),
      );
  SourceHealthSnapshot snapshot(String providerId) => SourceHealthSnapshot(
    _records.values.where(
      (e) =>
          e.providerId == providerId &&
          (!_managed.containsKey(providerId)
              ? e.configTag == null
              : !_stale.containsKey(providerId) &&
                    _managed[providerId] != null &&
                    e.configTag == _managed[providerId]),
    ),
  );

  int beginConfigurationReload() {
    unawaited(load());
    return ++_sequence;
  }

  /// Only an existing authoritative provider-list reload sets current identity.
  void setCurrentConfigurations(
    Iterable<({String id, bool managed, String? tag})> rows, {
    int? reloadTicket,
    Map<String, bool>? retryAllowed,
  }) {
    unawaited(load());
    final ticket = reloadTicket ?? ++_sequence;
    if (ticket <= _lastConfigurationReply) return;
    _lastConfigurationReply = ticket;
    final present = <String>{};
    for (final row in rows) {
      present.add(row.id);
      if ((_configurationInvalidated[row.id] ?? 0) <= ticket) {
        final tag = row.managed && HealthLease.validTag(row.tag)
            ? row.tag
            : null;
        final allowed = retryAllowed?[row.id] ?? false;
        final previous = _configurations[row.id];
        if (previous == null ||
            previous.managed != row.managed ||
            previous.configTag != tag ||
            previous.retryAllowed != allowed) {
          _configurations[row.id] = SourceConfigurationToken._(
            providerId: row.id,
            managed: row.managed,
            configTag: tag,
            retryAllowed: allowed,
            directory: _directory,
          );
        }
        _configurationInvalidated.remove(row.id);
      }
      if ((_stale[row.id] ?? 0) > ticket) continue;
      if (row.managed) {
        _managed[row.id] = HealthLease.validTag(row.tag) ? row.tag : null;
      } else {
        _managed.remove(row.id);
      }
      _stale.remove(row.id);
    }
    _managed.removeWhere(
      (id, _) => !present.contains(id) && (_stale[id] ?? 0) <= ticket,
    );
    _stale.removeWhere((id, ack) => !present.contains(id) && ack <= ticket);
    _configurations.removeWhere((id, _) => !present.contains(id));
    _configurationInvalidated.removeWhere(
      (id, ack) => !present.contains(id) && ack <= ticket,
    );
    _configurationSnapshot = Map.unmodifiable(_configurations);
    notifyListeners();
  }

  SourceConfigurationToken? captureConfiguration(String providerId) {
    final token = _configurations[providerId];
    if (token == null || !isConfigurationCurrent(token)) return null;
    return token;
  }

  bool isConfigurationCurrent(SourceConfigurationToken token) =>
      _directory == DiskCache.dataDir &&
      token._directory == _directory &&
      identical(_configurations[token.providerId], token) &&
      !_configurationInvalidated.containsKey(token.providerId) &&
      !_stale.containsKey(token.providerId) &&
      (!token.managed || HealthLease.validTag(token.configTag));

  bool _leaseBelongsToReplacedConfiguration(
    SourceConfigurationToken? configuration,
    HealthLease? lease,
  ) =>
      configuration != null &&
      configuration.managed &&
      configuration.matchesLease(lease) &&
      !isConfigurationCurrent(configuration);

  Future<void> load() {
    final directory = DiskCache.dataDir;
    if (_started && _directory == directory) {
      return _loadFuture ?? Future.value();
    }
    _started = true;
    _directory = directory;
    _persistTimer?.cancel();
    _persistTimer = null;
    _persistPending = false;
    _persistDirectory = null;
    _persistDataDirGen = DiskCache.dataDirGeneration;
    _records.clear();
    _issued.clear();
    _active.clear();
    _requestConfigurations.clear();
    _managed.clear();
    _stale.clear();
    _configurations.clear();
    _configurationSnapshot = const {};
    _configurationInvalidated.clear();
    _lastConfigurationReply = ++_sequence;
    _providerEpoch.clear();
    _providerTaggedEpoch.clear();
    _globalTaggedEpoch = 0;
    _invalidatedProviders.clear();
    _invalidatedTaggedProviders.clear();
    _invalidatedAllUntagged = false;
    _invalidatedAllTagged = false;
    final pending = _read(directory);
    _loadFuture = pending;
    return pending.whenComplete(() {
      // Share only an in-flight read, not a completed future bound to the
      // previous widget/test zone or an obsolete data-directory session.
      if (_directory == directory && identical(_loadFuture, pending)) {
        _loadFuture = null;
      }
    });
  }

  Future<void> _read(String? directory) async {
    if (directory == null || directory.isEmpty) return;
    final saved = await DiskCache.read(fileName);
    if (_directory != directory) return;
    final data = saved?.data;
    if (data is Map && data['schema'] == 1 && data['records'] is List) {
      var droppedAny = false;
      for (final raw in (data['records'] as List).take(_maxRecords)) {
        final record = SourceRequestHealth.fromJson(raw);
        if (record == null) continue;
        final blocked = record.configTag == null
            ? (_invalidatedAllUntagged ||
                  _invalidatedProviders.contains(record.providerId))
            : (_invalidatedAllTagged ||
                  _invalidatedTaggedProviders.contains(record.providerId));
        if (blocked) {
          droppedAny = true;
          continue;
        }
        final storageKey = _storageKey(record.requestKey, record.configTag);
        final live = _records[storageKey];
        if (live == null) {
          _records[storageKey] = record;
        } else if (live.lastSuccessAt == null &&
            record.lastSuccessAt != null) {
          // Merge historical success, never overwrite the newer request outcome.
          _records[storageKey] = SourceRequestHealth(
            providerId: live.providerId,
            configTag: live.configTag,
            operation: live.operation,
            requestKey: live.requestKey,
            checkedAt: live.checkedAt,
            succeeded: live.succeeded,
            failure: live.failure,
            lastSuccessAt: record.lastSuccessAt,
          );
        }
      }
      // The file read can finish after current requests have populated the map.
      // Bound the merged set, not just the file input or the live-only set.
      _pruneRecords();
      if (droppedAny) {
        _queuePersistence();
      }
      notifyListeners();
    }
  }

  Future<T> track<T>(
    String providerId,
    SourceOperation operation,
    Future<T> Function() request, {
    String resource = '',
    SourceFailure? Function(T result)? failureOf,
    void Function(HealthLease?)? onHealthLease,
    bool rejectReplacedConfiguration = false,
  }) async {
    // Diagnostic history must never hold up the actual source request.
    unawaited(load());
    final directory = _directory;
    final providerEpoch = _providerEpoch[providerId] ?? 0;
    // Share an immutable snapshot; request startup does not copy the registry.
    final configurations = _configurationSnapshot;
    final key = sha256
        .convert(
          utf8.encode(jsonEncode([providerId, operation.name, resource])),
        )
        .toString();
    final ticket = ++_sequence;
    _active.add(ticket);
    HealthLease? lease;
    var seen = false;
    var conflict = false;
    void capture(HealthLease? next) {
      if (seen &&
          (lease?.providerId != next?.providerId ||
              lease?.configTag != next?.configTag)) {
        conflict = true;
      }
      seen = true;
      lease = next;
      onHealthLease?.call(next);
    }

    void requireCurrentContent() {
      if (!rejectReplacedConfiguration) return;
      final actual = lease;
      final configuration = configurations[actual?.providerId ?? providerId];
      final replaced = actual == null
          ? (_providerEpoch[providerId] ?? 0) != providerEpoch ||
              (configuration != null && !isConfigurationCurrent(configuration))
          : _leaseBelongsToReplacedConfiguration(configuration, actual);
      if (conflict || _directory != directory ||
          directory != DiskCache.dataDir || replaced) {
        // A diagnostic may remain in history, but its old content must never
        // navigate, replace a catalogue, or open media under the new config.
        throw SourinCoreException('内容源配置已更新，请重试', 'source_changed');
      }
    }

    void record(SourceFailure? failure) {
      if (conflict || _directory != directory) return;
      final actual = lease;
      if (actual == null && (_providerEpoch[providerId] ?? 0) != providerEpoch)
        return;
      final owner = actual?.providerId ?? providerId;
      if (actual != null && _isTaggedTicketInvalidated(owner, ticket)) {
        return;
      }
      // Config equivalence alone cannot identify an A -> B -> A request.
      // A genuinely different native lease can still belong to the new config.
      if (_leaseBelongsToReplacedConfiguration(configurations[owner], actual)) {
        return;
      }
      final actualKey = owner == providerId
          ? key
          : sha256
                .convert(
                  utf8.encode(jsonEncode([owner, operation.name, resource])),
                )
                .toString();
      final partition = _storageKey(actualKey, actual?.configTag);
      if ((_issued[partition] ?? 0) > ticket) return;
      _issued[partition] = ticket;
      _record(
        owner,
        operation,
        actualKey,
        failure,
        configTag: actual?.configTag,
      );
    }

    try {
      final result = await withHealthLeaseObserver(request, capture);
      requireCurrentContent();
      record(failureOf?.call(result));
      return result;
    } catch (error) {
      requireCurrentContent();
      final cancelled =
          error is SourinCoreException &&
          (error.kind == 'cancelled' || error.kind == 'canceled');
      if (!cancelled) record(SourceFailure.fromError(error));
      rethrow;
    } finally {
      releaseTicket(ticket);
    }
  }

  void _record(
    String provider,
    SourceOperation operation,
    String key,
    SourceFailure? failure, {
    String? configTag,
  }) {
    final at = _clock();
    final storageKey = _storageKey(key, configTag);
    _records[storageKey] = SourceRequestHealth(
      providerId: provider,
      configTag: configTag,
      operation: operation,
      requestKey: key,
      checkedAt: at,
      succeeded: failure == null,
      lastSuccessAt: failure == null ? at : _records[storageKey]?.lastSuccessAt,
      failure: failure,
    );
    _pruneRecords();
    notifyListeners();
    _queuePersistence();
  }

  void _pruneRecords() {
    if (_records.length <= _maxRecords) return;
    final oldest = _records.values.toList()
      ..sort((a, b) => a.checkedAt.compareTo(b.checkedAt));
    for (final record in oldest.take(_records.length - _maxRecords)) {
      _records.remove(_storageKey(record.requestKey, record.configTag));
      // Retention eviction does not cancel a live request. Its ticket belongs
      // to track() and is released by that request's finally block.
    }
  }

  /// Configuration replacement invalidates only this provider's old outcomes.
  /// A late pre-edit request is not evidence about the new configuration.
  ///
  /// Pass [includeTagged] = `true` when the network environment changes (e.g.,
  /// per-source proxy switch) so tagged TVBox/CSP outcomes are also removed and
  /// filtered out of any pending cold read.
  Future<void> invalidateProvider(
    String providerId, {
    bool includeTagged = false,
  }) async {
    final reading = load();
    final directory = _directory;
    _configurations.remove(providerId);
    _configurationSnapshot = Map.unmodifiable(_configurations);
    _configurationInvalidated[providerId] = ++_sequence;
    // Unversioned outcomes have no immutable configuration identity. Fence
    // their pending replies and stored snapshots even when tagged history exists.
    _providerEpoch[providerId] = ++_sequence;
    _invalidatedProviders.add(providerId);
    if (includeTagged) {
      _providerTaggedEpoch[providerId] = ++_sequence;
      _invalidatedTaggedProviders.add(providerId);
    }
    _records.removeWhere(
      (_, record) =>
          record.providerId == providerId &&
          (includeTagged || record.configTag == null),
    );
    _queuePersistence();
    if (_managed.containsKey(providerId) ||
        _records.values.any(
          (r) => r.providerId == providerId && r.configTag != null,
        )) {
      _managed.putIfAbsent(providerId, () => null);
      _stale[providerId] = ++_sequence;
    }
    notifyListeners();
    await reading;
    if (_directory != directory) return;
  }

  int issueTicket() {
    unawaited(load());
    final ticket = ++_sequence;
    _active.add(ticket);
    _requestConfigurations[ticket] = _configurationSnapshot;
    return ticket;
  }

  void releaseTicket(int ticket) {
    _active.remove(ticket);
    _requestConfigurations.remove(ticket);
    if (_active.isEmpty) _issued.clear();
  }

  @visibleForTesting
  int get debugActiveTicketCount => _active.length;

  bool projectionStale(String providerId) => _stale.containsKey(providerId);

  Future<void> observe(
    String providerId,
    SourceOperation operation, {
    SourceFailure? failure,
    bool Function()? isCurrent,
    HealthLease? healthLease,
    int? issueTicket,
  }) async {
    final reading = load();
    final directory = _directory;
    final epoch = _providerEpoch[providerId] ?? 0;
    final taggedEpoch = _providerTaggedEpoch[providerId] ?? 0;
    final globalTaggedEpoch = _globalTaggedEpoch;
    await reading;
    if (providerId.isEmpty ||
        _directory != directory ||
        (issueTicket != null && !_active.contains(issueTicket)) ||
        (healthLease == null && issueTicket != null && issueTicket < epoch) ||
        (healthLease == null && (_providerEpoch[providerId] ?? 0) != epoch) ||
        (healthLease != null &&
            issueTicket == null &&
            ((_providerTaggedEpoch[providerId] ?? 0) != taggedEpoch ||
                _globalTaggedEpoch != globalTaggedEpoch)) ||
        (isCurrent != null && !isCurrent())) {
      return;
    }
    final key = sha256
        .convert(utf8.encode(jsonEncode([providerId, operation.name, ''])))
        .toString();
    final actualProvider = healthLease?.providerId ?? providerId;
    if (healthLease != null &&
        issueTicket != null &&
        _isTaggedTicketInvalidated(actualProvider, issueTicket)) {
      return;
    }
    if (_leaseBelongsToReplacedConfiguration(
      _requestConfigurations[issueTicket]?[actualProvider],
      healthLease,
    )) {
      return;
    }
    final actualKey = actualProvider == providerId
        ? key
        : sha256
              .convert(
                utf8.encode(jsonEncode([actualProvider, operation.name, ''])),
              )
              .toString();
    final partition = _storageKey(actualKey, healthLease?.configTag);
    if (issueTicket != null && (_issued[partition] ?? 0) > issueTicket) return;
    if (issueTicket != null) _issued[partition] = issueTicket;
    _record(
      actualProvider,
      operation,
      actualKey,
      failure,
      configTag: healthLease?.configTag,
    );
  }

  void _queuePersistence() {
    final directory = _directory;
    if (directory == null ||
        directory.isEmpty ||
        directory != DiskCache.dataDir) {
      return;
    }
    final dataDirGen = DiskCache.dataDirGeneration;
    _persistPending = true;
    _persistDirectory = directory;
    _persistDataDirGen = dataDirGen;
    if (persistDebounce <= Duration.zero) {
      _persistPending = false;
      _enqueueWrite(directory, dataDirGen);
      return;
    }
    if (_persistTimer != null) return;
    _persistTimer = _timerFactory(persistDebounce, () {
      _persistTimer = null;
      if (!_persistPending) return;
      final targetDir = _persistDirectory ?? _directory;
      final targetGen = _persistDataDirGen;
      _persistPending = false;
      _enqueueWrite(targetDir, targetGen);
    });
  }

  void _enqueueWrite(String? directory, int dataDirGen) {
    if (directory == null ||
        directory.isEmpty ||
        dataDirGen != DiskCache.dataDirGeneration) {
      return;
    }
    final reading = _loadFuture;
    final previous = _writes ?? Future<void>.value();
    final pending = previous.then((_) async {
      if (reading != null) await reading;
      if (directory != _directory ||
          directory != DiskCache.dataDir ||
          dataDirGen != DiskCache.dataDirGeneration) {
        return;
      }
      _persistWriteCount++;
      await DiskCache.write(fileName, {
        'schema': 1,
        'records': _records.values.map((e) => e.toJson()).toList(),
      }, at: _clock());
    });
    _writes = pending;
    unawaited(
      pending.whenComplete(() {
        if (identical(_writes, pending)) _writes = null;
      }),
    );
  }

  /// Allows callers/tests to wait for actual persistence, not just notification.
  Future<void> flush() {
    _persistTimer?.cancel();
    _persistTimer = null;
    if (_persistPending) {
      final targetDir = _persistDirectory ?? _directory;
      final targetGen = _persistDataDirGen;
      _persistPending = false;
      _enqueueWrite(targetDir, targetGen);
    }
    return _writes ?? Future<void>.value();
  }

  @override
  void dispose() {
    _persistTimer?.cancel();
    _persistTimer = null;
    _persistPending = false;
    super.dispose();
  }
}

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'douban_autoplay_resolver.dart' show DoubanAutoPlayResolver;
import 'ffi.dart';
import 'work_search_cache.dart' show WorkSearchCache;

class DiscoveredSource {
  static const unsupportedLabel = '暂不支持自动校验';
  static const deferredLabel = '本轮未校验';

  DiscoveredSource(Map<String, dynamic> json)
    : id = json['id'] as String? ?? '',
      name = json['name'] as String? ?? '',
      repository = json['repository'] as String? ?? '',
      api = json['api'] as String?,
      status = json['status'] as String? ?? '',
      message = json['message'] as String? ?? '',
      providerId = json['providerId'] as String?,
      installed = json['installed'] == true,
      checkedAt = json['checkedAt'] as int? ?? 0;
  final String id, name, repository, status, message;
  final String? providerId, api;
  final int checkedAt;
  final bool installed;
  bool get opensPanAccounts => status == 'panAccounts';
  bool get opensPushLink => status == 'pushLink';
  bool get isTool => opensPanAccounts || opensPushLink;
  bool get requiresAuthorization => status == 'manualAuthorization';
  bool get needsConfiguration => status == 'needsConfiguration';
  bool get isDeferred => status == 'deferred';
  bool get canEnable => (status == 'ready' || requiresAuthorization) && !installed;
  String get statusLabel => installed ? '已加入源页面' : switch (status) {
    'ready' => '启用',
    'manualAuthorization' => '校验并启用',
    'needsConfiguration' => '待配置',
    'unsupported' => unsupportedLabel,
    'deferred' => deferredLabel,
    'failed' => '校验失败',
    _ => '待校验',
  };
}

class DiscoveryNotice {
  DiscoveryNotice(Map<String, dynamic> json)
    : text = json['text'] as String? ?? '',
      unread = json['unread'] == true,
      at = json['at'] as int? ?? 0;
  final String text;
  final bool unread;
  final int at;
}

class DiscoverySnapshot {
  DiscoverySnapshot(Map<String, dynamic> json)
    : proxyUrl = json['proxyUrl'] as String? ?? '',
      automatic = json['automatic'] == true,
      running = json['running'] == true,
      tokenConfigured = json['tokenConfigured'] == true,
      tokenError = json['tokenError'] as String? ?? '',
      lastError = json['lastError'] as String? ?? '',
      lastScan = json['lastScan'] as int? ?? 0,
      candidates = (json['candidates'] as List? ?? [])
          .map((e) => DiscoveredSource(Map<String, dynamic>.from(e as Map)))
          .toList(),
      notices = (json['notices'] as List? ?? [])
          .map((e) => DiscoveryNotice(Map<String, dynamic>.from(e as Map)))
          .toList();
  final String proxyUrl, lastError, tokenError;
  final bool automatic, running, tokenConfigured;
  final int lastScan;
  final List<DiscoveredSource> candidates;
  final List<DiscoveryNotice> notices;
  // Reuse the current snapshot. Multiple claims on an ID are not a reliable match.
  late final Map<String, String?> _installedApis = _indexInstalledApis();
  Map<String, String?> _indexInstalledApis() {
    final result = <String, String?>{};
    for (final candidate in candidates) {
      final id = candidate.providerId;
      if (candidate.installed && id != null && id.isNotEmpty) {
        result[id] = result.containsKey(id) ? null : candidate.api;
      }
    }
    return result;
  }

  String? installedApiFor(String providerId) => _installedApis[providerId];

  int get unread => notices.where((n) => n.unread).length;
  int get readyCount => candidates.where((c) => c.status == 'ready').length;
  int get toolCount => candidates.where((c) => c.isTool).length;
  int get unsupportedCount => candidates.where((c) => c.status == 'unsupported').length;
  int get failedCount => candidates.where((c) => c.status == 'failed').length;
  int get deferredCount => candidates.where((c) => c.isDeferred).length;
  int get authorizationCount => candidates.where((c) => c.requiresAuthorization).length;
  int get configurationCount => candidates.where((c) => c.needsConfiguration).length;
}

abstract final class SourceDiscoveryService {
  static final current = ValueNotifier<DiscoverySnapshot?>(null);
  static Future<DiscoverySnapshot>? _pending;
  static Future<void>? _updates;
  static int _revision = 0;
  static Future<DiscoverySnapshot> _call(
    String command, [
    Map<String, dynamic>? args,
  ]) async {
    final response = await SourinCore.callAsync(command, args);
    return DiscoverySnapshot(
      Map<String, dynamic>.from(response as Map),
    );
  }

  static Future<DiscoverySnapshot> refresh() {
    if (_pending != null) return _pending!;
    final revision = _revision;
    late final Future<DiscoverySnapshot> request;
    request = _call('source_discovery_status').then((snapshot) {
      if (revision == _revision) current.value = snapshot;
      return current.value ?? snapshot;
    }).whenComplete(() {
      if (identical(_pending, request)) _pending = null;
    });
    _pending = request;
    return request;
  }

  static void _invalidateReads() {
    _revision++;
    _pending = null;
  }

  static Future<DiscoverySnapshot> _update(
    String command, [
    Map<String, dynamic>? args,
  ]) {
    // Reads issued before an action, or while it is still running, must not
    // undo the result when their responses arrive after the action completes.
    _invalidateReads();
    final update = (_updates ?? Future<void>.value()).then((_) async {
      // A new page can submit while a disposed page's action is outstanding.
      // Order the actual commands so persisted state follows the user's order.
      _invalidateReads();
      try {
        final snapshot = await _call(command, args);
        current.value = snapshot;
        return snapshot;
      } finally {
        _invalidateReads();
      }
    });
    late final Future<void> pending;
    void release() {
      if (identical(_updates, pending)) _updates = null;
    }
    pending = update.then<void>((_) => release(), onError: (Object _) => release());
    _updates = pending;
    return update;
  }

  static Future<DiscoverySnapshot> configure(bool automatic) =>
      _update('source_discovery_configure', {'automatic': automatic});
  static Future<DiscoverySnapshot> scan() => _update('source_discovery_scan');
  static Future<DiscoverySnapshot> saveToken(String token) =>
      _update('source_discovery_token_save', {'token': token});
  static Future<DiscoverySnapshot> clearToken() => _update('source_discovery_token_clear');
  static Future<DiscoverySnapshot> enable(String id) async {
    final snapshot = await _update('source_discovery_enable', {'id': id});
    WorkSearchCache.invalidateForProvidersChanged();
    DoubanAutoPlayResolver.invalidateEnabledProvidersCache();
    return snapshot;
  }
  static Future<DiscoverySnapshot> markRead() => _update('source_discovery_read');
}

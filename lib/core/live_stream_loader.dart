import 'package:flutter/foundation.dart' show visibleForTesting;

import 'ffi.dart';
import 'sourin_api.dart';

/// 直播频道流式加载事件。
sealed class LiveStreamEvent {
  const LiveStreamEvent();
}

/// 流式拉取启动，告知本次待查询的启用直播源总数。
final class LiveStreamInitEvent extends LiveStreamEvent {
  const LiveStreamInitEvent({required this.total});

  final int total;
}

/// 单个直播源返回了频道分组。
final class LiveStreamGroupEvent extends LiveStreamEvent {
  const LiveStreamGroupEvent({
    required this.group,
    required this.done,
    required this.total,
  });

  final LiveGroup group;
  final int done;
  final int total;
}

/// 单个直播源返回成功但没有可用频道。
final class LiveStreamProviderEmptyEvent extends LiveStreamEvent {
  const LiveStreamProviderEmptyEvent({
    required this.provider,
    required this.providerName,
    required this.done,
    required this.total,
  });

  final String provider;
  final String providerName;
  final int done;
  final int total;
}

/// 单个直播源拉取失败，其余源继续推进。
final class LiveStreamProviderErrorEvent extends LiveStreamEvent {
  const LiveStreamProviderErrorEvent({
    required this.provider,
    required this.providerName,
    required this.error,
    required this.done,
    required this.total,
  });

  final String provider;
  final String providerName;
  final String error;
  final int done;
  final int total;
}

/// 本轮所有启用直播源均已完成。
final class LiveStreamDoneEvent extends LiveStreamEvent {
  const LiveStreamDoneEvent({required this.done, required this.total});

  final int done;
  final int total;
}

/// 事件回调；返回 `false` 表示调用方主动取消本次流式读取。
typedef LiveStreamEventHandler = bool Function(LiveStreamEvent event);

/// 测试注入的流式加载器签名。
typedef LiveStreamDebugLoader = Future<void> Function(
  LiveStreamEventHandler onEvent,
);

/// 直播频道流式加载器。
///
/// 优先通过 `SourinCore.callStream('live_channels_stream', ...)` 逐源消费频道；
/// 当存在测试桩或旧核心尚不支持该流式命令时，平滑回退到批量拉取并转换为同构事件流。
abstract final class LiveStreamLoader {
  static const String streamCommand = 'live_channels_stream';

  @visibleForTesting
  static LiveStreamDebugLoader? debugStreamLoader;

  /// 解析核心返回的单条流式 JSON 事件；未知类型返回 `null`。
  static LiveStreamEvent? parseEvent(dynamic raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final kind = map['kind']?.toString();
    final done = _parseInt(map['done']);
    final total = _parseInt(map['total']);
    switch (kind) {
      case 'init':
        return LiveStreamInitEvent(total: total);
      case 'group':
        final source = map['group'] is Map
            ? Map<String, dynamic>.from(map['group'] as Map)
            : Map<String, dynamic>.from(map);
        if (!source.containsKey('probeLiveOnly') &&
            source.containsKey('probe_live_only')) {
          source['probeLiveOnly'] = source['probe_live_only'];
        }
        if (!source.containsKey('hasCatalog') &&
            source.containsKey('has_catalog')) {
          source['hasCatalog'] = source['has_catalog'];
        }
        return LiveStreamGroupEvent(
          group: LiveGroup.fromJson(source),
          done: done,
          total: total,
        );
      case 'provider_empty':
        final provider = map['provider']?.toString() ?? '';
        final providerName = _providerNameOf(map, provider);
        return LiveStreamProviderEmptyEvent(
          provider: provider,
          providerName: providerName,
          done: done,
          total: total,
        );
      case 'provider_error':
        final provider = map['provider']?.toString() ?? '';
        final providerName = _providerNameOf(map, provider);
        final error = map['error']?.toString() ?? '直播源加载失败';
        return LiveStreamProviderErrorEvent(
          provider: provider,
          providerName: providerName,
          error: error,
          done: done,
          total: total,
        );
      case 'done':
        return LiveStreamDoneEvent(done: done, total: total);
      default:
        return null;
    }
  }

  /// 判断核心异常是否属于当前核心尚未实现该流式命令，用于平滑回退。
  static bool isUnsupportedStreamError(SourinCoreException error) {
    if (error.kind == 'unsupported') return true;
    final lower = error.message.toLowerCase();
    return lower.contains('sourin_call_stream') ||
        lower.contains('只支持') ||
        lower.contains('只支') ||
        lower.contains('不支持') ||
        lower.contains('unsupported') ||
        lower.contains('unknown') ||
        lower.contains('未知') ||
        lower.contains('未实现') ||
        lower.contains('unimplemented') ||
        lower.contains('not found');
  }

  /// 启动一轮直播频道加载并逐源分发事件。
  ///
  /// 路由顺序：
  /// 1. [debugStreamLoader]（流式测试注入）；
  /// 2. [legacyFetcher]（既有测试注入的批量加载器）；
  /// 3. `SourinCore.debugCallAsyncTransport`（既有传输层测试桩）；
  /// 4. 生产默认走 `SourinCore.callStream('live_channels_stream', ...)`，
  ///    核心不支持时回退 `SourinApi.getLiveChannels()`。
  static Future<void> load({
    required LiveStreamEventHandler onEvent,
    Future<List<LiveGroup>> Function()? legacyFetcher,
  }) async {
    final debugLoader = debugStreamLoader;
    if (debugLoader != null) {
      var sawDone = false;
      var cancelled = false;
      var lastDone = 0;
      var total = 0;
      await debugLoader((event) {
        if (cancelled) return false;
        switch (event) {
          case LiveStreamInitEvent(total: final t):
            if (t > total) total = t;
          case LiveStreamGroupEvent(done: final d, total: final t):
            lastDone = d;
            if (t > total) total = t;
          case LiveStreamProviderEmptyEvent(done: final d, total: final t):
            lastDone = d;
            if (t > total) total = t;
          case LiveStreamProviderErrorEvent(done: final d, total: final t):
            lastDone = d;
            if (t > total) total = t;
          case LiveStreamDoneEvent(done: final d, total: final t):
            sawDone = true;
            lastDone = d;
            if (t > total) total = t;
        }
        final keep = onEvent(event);
        if (!keep) cancelled = true;
        return keep;
      });
      if (!cancelled && !sawDone) {
        onEvent(LiveStreamDoneEvent(done: lastDone, total: total));
      }
      return;
    }

    if (legacyFetcher != null) {
      final groups = await legacyFetcher();
      _emitBatch(groups, onEvent);
      return;
    }

    // 既有测试通过 debugCallAsyncTransport 拦截 get_live_channels；
    // 命中测试传输桩时不绕过它直连底层 FFI 流式通道。
    // ignore: invalid_use_of_visible_for_testing_member
    if (SourinCore.debugCallAsyncTransport != null) {
      final groups = await SourinApi.getLiveChannels();
      _emitBatch(groups, onEvent);
      return;
    }

    var receivedAny = false;
    var cancelled = false;
    var sawDone = false;
    var lastDone = 0;
    var total = 0;
    try {
      await SourinCore.callStream(streamCommand, const <String, dynamic>{}, (
        dynamic raw,
      ) {
        if (cancelled) return false;
        final event = parseEvent(raw);
        if (event == null) return true;
        receivedAny = true;
        switch (event) {
          case LiveStreamInitEvent(total: final t):
            if (t > total) total = t;
          case LiveStreamGroupEvent(done: final d, total: final t):
            lastDone = d;
            if (t > total) total = t;
          case LiveStreamProviderEmptyEvent(done: final d, total: final t):
            lastDone = d;
            if (t > total) total = t;
          case LiveStreamProviderErrorEvent(done: final d, total: final t):
            lastDone = d;
            if (t > total) total = t;
          case LiveStreamDoneEvent(done: final d, total: final t):
            sawDone = true;
            lastDone = d;
            if (t > total) total = t;
        }
        final keep = onEvent(event);
        if (!keep) cancelled = true;
        return keep;
      });
    } on SourinCoreException catch (e) {
      if (!receivedAny && !cancelled && isUnsupportedStreamError(e)) {
        final groups = await SourinApi.getLiveChannels();
        _emitBatch(groups, onEvent);
        return;
      }
      rethrow;
    }

    if (!cancelled && !sawDone) {
      onEvent(LiveStreamDoneEvent(done: lastDone, total: total));
    }
  }

  static void _emitBatch(
    List<LiveGroup> groups,
    LiveStreamEventHandler onEvent,
  ) {
    final total = groups.length;
    if (!onEvent(LiveStreamInitEvent(total: total))) return;
    var done = 0;
    for (final group in groups) {
      done++;
      final keep = group.channels.isEmpty
          ? onEvent(
              LiveStreamProviderEmptyEvent(
                provider: group.provider,
                providerName: group.providerName,
                done: done,
                total: total,
              ),
            )
          : onEvent(
              LiveStreamGroupEvent(
                group: group,
                done: done,
                total: total,
              ),
            );
      if (!keep) return;
    }
    onEvent(LiveStreamDoneEvent(done: done, total: total));
  }

  static int _parseInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value) ?? 0;
    return 0;
  }

  static String _providerNameOf(Map<String, dynamic> map, String fallback) {
    final camel = map['providerName']?.toString();
    if (camel != null && camel.isNotEmpty) return camel;
    final snake = map['provider_name']?.toString();
    if (snake != null && snake.isNotEmpty) return snake;
    return fallback;
  }
}

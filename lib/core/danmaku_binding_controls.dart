import 'dart:convert';

import 'batch_bind.dart' show DanmakuBindChannel;
import 'danmaku.dart' show DanmakuComment;
import 'ui_prefs.dart';

/// Identity of one binding in one work/episode. No playback URL or token is used.
class DanmakuBindingIdentity {
  const DanmakuBindingIdentity({
    required this.provider,
    required this.contentId,
    required this.episodeIndex,
    required this.channel,
    this.bindId = 0,
    this.bindKey = '',
    this.pluginId = '',
  });
  final String provider, contentId;
  final int episodeIndex, bindId;
  final String bindKey;
  final String pluginId;
  final DanmakuBindChannel channel;

  bool get isValid =>
      provider.trim().isNotEmpty &&
      contentId.trim().isNotEmpty &&
      episodeIndex >= 0 &&
      (bindId > 0 || bindKey.trim().isNotEmpty);

  String get preferenceKey {
    final idPart = bindKey.trim().isNotEmpty ? bindKey.trim() : bindId;
    final cleanPlugin = pluginId.trim();
    final payload = cleanPlugin.isNotEmpty
        ? [provider, contentId, episodeIndex, channel.name, cleanPlugin, idPart]
        : [provider, contentId, episodeIndex, channel.name, idPart];
    final encoded = base64Url.encode(utf8.encode(jsonEncode(payload)));
    return 'dsh.danmaku.binding.control.v1.$encoded';
  }
}

/// User delta only: the service's Match.shift is already in original comments.
class DanmakuBindingControl {
  const DanmakuBindingControl({this.enabled = true, this.offsetSeconds = 0});
  final bool enabled;
  final double offsetSeconds;
  DanmakuBindingControl copyWith({bool? enabled, double? offsetSeconds}) =>
      DanmakuBindingControl(
        enabled: enabled ?? this.enabled,
        offsetSeconds: offsetSeconds ?? this.offsetSeconds,
      );
}

DanmakuBindingControl loadDanmakuBindingControl(
  DanmakuBindingIdentity identity,
) {
  if (!identity.isValid ||
      identity.channel == DanmakuBindChannel.sourceNative) {
    return const DanmakuBindingControl();
  }
  final raw = UiPrefs.get(identity.preferenceKey);
  if (raw == null) return const DanmakuBindingControl();
  try {
    final json = jsonDecode(raw);
    if (json is! Map ||
        json['v'] != 1 ||
        json['enabled'] is! bool ||
        json['offset'] is! num)
      return const DanmakuBindingControl();
    final offset = (json['offset'] as num).toDouble();
    if (!offset.isFinite) return const DanmakuBindingControl();
    return DanmakuBindingControl(
      enabled: json['enabled'] as bool,
      offsetSeconds: offset,
    );
  } on FormatException {
    return const DanmakuBindingControl();
  }
}

/// Keeps UiPrefs' existing synchronous memory/delayed disk-write contract.
/// This does not create a disk acknowledgement that UiPrefs does not provide.
void saveDanmakuBindingControl(
  DanmakuBindingIdentity identity,
  DanmakuBindingControl control,
) {
  if (!identity.isValid || !control.offsetSeconds.isFinite) {
    throw ArgumentError('Invalid danmaku binding control');
  }
  if (identity.channel == DanmakuBindChannel.sourceNative) return;
  UiPrefs.set(
    identity.preferenceKey,
    jsonEncode({
      'v': 1,
      'enabled': control.enabled,
      'offset': control.offsetSeconds,
    }),
  );
}

void clearDanmakuBindingControl(DanmakuBindingIdentity identity) {
  if (!identity.isValid || identity.channel == DanmakuBindChannel.sourceNative)
    return;
  UiPrefs.remove(identity.preferenceKey);
}

const String _kDanmakuFeedsDisabledKey = 'danmaku.feeds.disabled';

/// Reads the existing global source preference, shared by the modal and host.
///
/// - `sourceNative` (and legacy `biliSource`) are always allowed;
/// - legacy `biliExternal` is silently treated as disabled;
/// - `plugin` and per-plugin `plugin:<id>` default to enabled unless explicitly
///   disabled in `danmaku.feeds.disabled`;
/// - `danApi` and `localService` follow `danmaku.feeds.enabled`.
bool loadDanmakuGlobalFeedAllowed(String feedName, {bool sourceNative = false}) {
  final name = feedName.trim();
  if (sourceNative || name == 'sourceNative' || name == 'biliSource') {
    return true;
  }
  if (name == 'biliExternal') return false;
  if (name == 'plugin' || name.startsWith('plugin:')) {
    final disabledRaw = UiPrefs.get(_kDanmakuFeedsDisabledKey);
    if (disabledRaw != null && disabledRaw.trim().isNotEmpty) {
      final disabled = disabledRaw
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toSet();
      if (disabled.contains(name)) return false;
      if (name.startsWith('plugin:') && disabled.contains('plugin')) {
        return false;
      }
    }
    return true;
  }
  const optional = {'danApi', 'localService'};
  if (!optional.contains(name)) return true;
  final raw = UiPrefs.get('danmaku.feeds.enabled');
  return raw == null || raw.split(',').contains(name);
}

/// Toggles an independent danmaku plugin feed (`plugin:<id>` or `plugin`).
void setDanmakuPluginFeedAllowed(String pluginIdOrFeed, bool allowed) {
  final trimmed = pluginIdOrFeed.trim();
  if (trimmed.isEmpty) return;
  final feedKey =
      (trimmed == 'plugin' || trimmed.startsWith('plugin:'))
          ? trimmed
          : 'plugin:$trimmed';
  final raw = UiPrefs.get(_kDanmakuFeedsDisabledKey) ?? '';
  final set = raw
      .split(',')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toSet();
  if (allowed) {
    set.remove(feedKey);
  } else {
    set.add(feedKey);
  }
  if (set.isEmpty) {
    UiPrefs.remove(_kDanmakuFeedsDisabledKey);
  } else {
    UiPrefs.set(_kDanmakuFeedsDisabledKey, (set.toList()..sort()).join(','));
  }
}

/// Applies the user delta once to unmodified source comments, not merged output.
/// Callers must keep their original feed samples for every subsequent edit.
/// Negative times follow the existing parser policy: omit, never clamp to zero.
List<DanmakuComment> applyDanmakuBindingControl(
  List<DanmakuComment> original,
  DanmakuBindingControl control, {
  bool sourceNative = false,
  bool globalEnabled = true,
}) {
  if (sourceNative) return List<DanmakuComment>.of(original);
  if (!control.offsetSeconds.isFinite) {
    throw ArgumentError('Invalid danmaku offset');
  }
  if (!globalEnabled || !control.enabled) return const <DanmakuComment>[];
  if (control.offsetSeconds == 0) return List<DanmakuComment>.of(original);
  return [
    for (final c in original)
      if ((c.time + control.offsetSeconds).isFinite &&
          c.time + control.offsetSeconds >= 0)
        DanmakuComment(
          cid: c.cid,
          time: c.time + control.offsetSeconds,
          text: c.text,
          mode: c.mode,
          color: c.color,
          userId: c.userId,
        ),
  ];
}

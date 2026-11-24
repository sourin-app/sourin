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
    required this.bindId,
  });
  final String provider, contentId;
  final int episodeIndex, bindId;
  final DanmakuBindChannel channel;
  bool get isValid =>
      provider.trim().isNotEmpty &&
      contentId.trim().isNotEmpty &&
      episodeIndex >= 0 &&
      bindId > 0;
  String get preferenceKey =>
      'dsh.danmaku.binding.control.v1.' +
      base64Url.encode(
        utf8.encode(
          jsonEncode([provider, contentId, episodeIndex, channel.name, bindId]),
        ),
      );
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

/// Reads the existing global source preference, shared by the modal and host.
bool loadDanmakuGlobalFeedAllowed(String feedName, {bool sourceNative = false}) {
  if (sourceNative || feedName == 'biliSource' || feedName == 'plugin') return true;
  const optional = {'danApi', 'biliExternal', 'localService'};
  if (!optional.contains(feedName)) return true;
  final raw = UiPrefs.get('danmaku.feeds.enabled');
  return raw == null || raw.split(',').contains(feedName);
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

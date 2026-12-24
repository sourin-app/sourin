import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;

import 'ui_prefs.dart';

enum HomeClickAction {
  autoPlay,
  detail;

  String get label => switch (this) {
    HomeClickAction.autoPlay => '直接进入播放页',
    HomeClickAction.detail => '进入影视详情页',
  };

  String get shortLabel => switch (this) {
    HomeClickAction.autoPlay => '直接播放',
    HomeClickAction.detail => '影视详情',
  };

  String get description => switch (this) {
    HomeClickAction.autoPlay => '自动寻源并按观看历史续播，指定源优先起播',
    HomeClickAction.detail => '打开单页影视详情，支持手动切换可用源与选集',
  };

  static HomeClickAction parse(String? raw) => switch (raw?.trim()) {
    'autoPlay' || 'auto_play' || 'autoplay' => HomeClickAction.autoPlay,
    'detail' => HomeClickAction.detail,
    _ => HomeClickAction.detail,
  };

  static HomeClickAction fromName(String? raw) => parse(raw);
}

abstract final class HomeClickActionStore {
  static const HomeClickAction defaultAction = HomeClickAction.detail;

  static final ValueNotifier<HomeClickAction> current =
      ValueNotifier<HomeClickAction>(_readPref());

  static HomeClickAction _readPref() {
    final stored = UiPrefs.get(UiPrefs.homeClickActionKey);
    if (stored == null) {
      // Legacy 'direct' home mode maps to classic layout + autoPlay action.
      if (UiPrefs.get(UiPrefs.homeModeKey)?.trim() == 'direct') {
        return HomeClickAction.autoPlay;
      }
      return defaultAction;
    }
    return HomeClickAction.parse(stored);
  }

  static void _writePref(HomeClickAction action) {
    if (action == defaultAction) {
      UiPrefs.remove(UiPrefs.homeClickActionKey);
    } else {
      UiPrefs.set(UiPrefs.homeClickActionKey, action.name);
    }
  }

  static void set(HomeClickAction action) {
    _writePref(action);
    if (current.value == action) return;
    current.value = action;
  }

  static void syncFromPrefs() {
    current.value = _readPref();
  }

  @visibleForTesting
  static void resetForTest([HomeClickAction action = defaultAction]) {
    _writePref(action);
    current.value = action;
  }
}

import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;

import 'ui_prefs.dart';

enum HomeLayoutMode {
  classic,
  cinema;

  String get label => switch (this) {
    HomeLayoutMode.classic => '经典',
    HomeLayoutMode.cinema => '影院大图',
  };

  String get shortLabel => switch (this) {
    HomeLayoutMode.classic => '经典',
    HomeLayoutMode.cinema => '影院',
  };

  String get description => switch (this) {
    HomeLayoutMode.classic => '分类榜单与海报网格，信息紧凑清晰',
    HomeLayoutMode.cinema => '全宽焦点大图与分类榜单，沉浸浏览体验',
  };

  static HomeLayoutMode parse(String? raw) => switch (raw?.trim()) {
    'classic' => HomeLayoutMode.classic,
    'cinema' => HomeLayoutMode.cinema,
    // Legacy 'direct' layout mode is retired and maps to classic.
    'direct' => HomeLayoutMode.classic,
    _ => HomeLayoutMode.cinema,
  };

  static HomeLayoutMode fromName(String? raw) => parse(raw);
}

abstract final class HomeModeStore {
  static const HomeLayoutMode defaultMode = HomeLayoutMode.cinema;

  static final ValueNotifier<HomeLayoutMode> current =
      ValueNotifier<HomeLayoutMode>(_readPref());

  static HomeLayoutMode _readPref() {
    final stored = UiPrefs.get(UiPrefs.homeModeKey);
    if (stored == null) return defaultMode;
    return HomeLayoutMode.parse(stored);
  }

  static void _writePref(HomeLayoutMode mode) {
    if (mode == defaultMode) {
      UiPrefs.remove(UiPrefs.homeModeKey);
    } else {
      UiPrefs.set(UiPrefs.homeModeKey, mode.name);
    }
  }

  static void set(HomeLayoutMode mode) {
    _writePref(mode);
    if (current.value == mode) return;
    current.value = mode;
  }

  static void syncFromPrefs() {
    current.value = _readPref();
  }

  @visibleForTesting
  static void resetForTest([HomeLayoutMode mode = defaultMode]) {
    _writePref(mode);
    current.value = mode;
  }
}

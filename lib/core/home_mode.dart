import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;

import 'ui_prefs.dart';

enum HomeLayoutMode {
  classic,
  cinema,
  direct;

  String get label => switch (this) {
    HomeLayoutMode.classic => '经典详情',
    HomeLayoutMode.cinema => '影院大图',
    HomeLayoutMode.direct => '直接播放',
  };

  String get shortLabel => switch (this) {
    HomeLayoutMode.classic => '经典',
    HomeLayoutMode.cinema => '影院',
    HomeLayoutMode.direct => '直播',
  };

  String get description => switch (this) {
    HomeLayoutMode.classic => '保留原有首页布局，点击普通源进详情页，点击豆瓣榜单自动寻源播放',
    HomeLayoutMode.cinema => '全宽焦点大图与分类榜单，点击作品弹出选源面板直接进入播放',
    HomeLayoutMode.direct => '保留当前首页布局，点击作品优先播放当前源，失败自动回退其他可用源',
  };

  static HomeLayoutMode fromName(String? raw) => switch (raw?.trim()) {
    'classic' => HomeLayoutMode.classic,
    'cinema' => HomeLayoutMode.cinema,
    'direct' => HomeLayoutMode.direct,
    _ => HomeLayoutMode.classic,
  };
}

abstract final class HomeModeStore {
  static const HomeLayoutMode defaultMode = HomeLayoutMode.classic;

  static final ValueNotifier<HomeLayoutMode> current =
      ValueNotifier<HomeLayoutMode>(_readPref());

  static HomeLayoutMode _readPref() => HomeLayoutMode.fromName(UiPrefs.homeMode);

  static void set(HomeLayoutMode mode) {
    UiPrefs.setHomeMode(mode.name);
    if (current.value == mode) return;
    current.value = mode;
  }

  static void syncFromPrefs() {
    current.value = _readPref();
  }

  @visibleForTesting
  static void resetForTest([HomeLayoutMode mode = defaultMode]) {
    UiPrefs.setHomeMode(mode.name);
    current.value = mode;
  }
}

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../shell.dart' show AppTab;
import 'tokens.dart';
import 'widgets/motion_prefs.dart';

/// 底部/侧边导航栏再次点击当前激活 Tab 时的回顶分发总线。
abstract final class TabScrollToTopRegistry {
  static final Map<AppTab, Set<VoidCallback>> _handlers =
      <AppTab, Set<VoidCallback>>{};

  /// 为指定 [tab] 注册回顶回调，返回解绑函数（在 `State.dispose` 中调用）。
  static VoidCallback register(AppTab tab, VoidCallback onScrollToTop) {
    final set = _handlers.putIfAbsent(tab, () => <VoidCallback>{});
    set.add(onScrollToTop);
    return () {
      final current = _handlers[tab];
      if (current == null) return;
      current.remove(onScrollToTop);
      if (current.isEmpty) _handlers.remove(tab);
    };
  }

  /// 分发指定 [tab] 的回顶请求。
  static void dispatch(AppTab tab) {
    final listeners = _handlers[tab];
    if (listeners == null || listeners.isEmpty) return;
    for (final fn in List<VoidCallback>.from(listeners)) {
      fn();
    }
  }
}

/// 将 [controller] 平滑滚回顶部（无挂载客户端或已在顶部时无操作）。
Future<void> scrollControllerToTop(
  ScrollController controller, {
  BuildContext? context,
  Duration duration = Motion.base,
  Curve curve = Curves.easeOutCubic,
}) async {
  if (!controller.hasClients) return;
  final effectiveDuration = context != null && context.mounted
      ? MotionPrefs.duration(context, duration)
      : duration;
  final effectiveCurve = context != null && context.mounted
      ? MotionPrefs.curve(context, curve)
      : curve;
  final animations = <Future<void>>[];
  for (final pos in controller.positions) {
    if (!pos.hasPixels || !pos.hasContentDimensions) continue;
    final top = pos.minScrollExtent;
    if (pos.pixels <= top) continue;
    if (effectiveDuration == Duration.zero) {
      pos.jumpTo(top);
    } else {
      animations.add(
        pos.animateTo(top, duration: effectiveDuration, curve: effectiveCurve),
      );
    }
  }
  await Future.wait(animations);
}

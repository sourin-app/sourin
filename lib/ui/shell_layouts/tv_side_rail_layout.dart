import 'package:flutter/widgets.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;

import '../../shell.dart' show AppTab;
import '../spatial_nav.dart' show SideRailMarker;
import '../tv/tv_rail_controller.dart';
import '../widgets/motion_prefs.dart';
import 'miuix_shell_navigation.dart';
import 'shell_layout.dart';

class TvSideRailShellLayout extends ShellLayout {
  const TvSideRailShellLayout({
    required this.controller,
    required this.unread,
    this.nav,
    this.onExitToContent,
  });

  static const double collapsedWidth = 76;
  static const double expandedWidth = 212;
  static const Duration expandDuration = Duration(milliseconds: 180);
  static const Curve expandCurve = Curves.easeOutCubic;

  static const Key railContainerKey = ValueKey<String>('tv-side-rail-panel');
  static const Key contentPaneKey = ValueKey<String>('tv-side-rail-content');
  static const Key scrimKey = ValueKey<String>('tv-side-rail-scrim');

  final TvRailController controller;
  final int unread;
  final Widget? nav;
  final VoidCallback? onExitToContent;

  @override
  String get id => 'tvSideRail';

  @override
  String get label => 'TV 侧边导航栏';

  @override
  Widget build({
    required BuildContext context,
    required AppTab current,
    required ValueChanged<AppTab> onSelect,
    required Widget body,
    required List<AppTab> tabs,
  }) {
    final content = FocusScope(
      node: controller.contentScopeNode,
      child: Padding(
        key: contentPaneKey,
        padding: const EdgeInsetsDirectional.only(start: collapsedWidth),
        child: body,
      ),
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(child: content),
        Positioned.fill(
          child: ValueListenableBuilder<bool>(
            valueListenable: controller.expanded,
            builder: (context, expanded, _) {
              final duration = MotionPrefs.duration(context, expandDuration);
              final curve = MotionPrefs.curve(context, expandCurve);
              return IgnorePointer(
                ignoring: !expanded,
                child: AnimatedOpacity(
                  key: scrimKey,
                  opacity: expanded ? 1.0 : 0.0,
                  duration: duration,
                  curve: curve,
                  child: const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.centerLeft,
                        end: Alignment.centerRight,
                        stops: <double>[0.0, 0.45, 1.0],
                        colors: <Color>[
                          Color(0x99000000),
                          Color(0x52000000),
                          Color(0x14000000),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        PositionedDirectional(
          start: 0,
          top: 0,
          bottom: 0,
          child: ValueListenableBuilder<bool>(
            valueListenable: controller.expanded,
            builder: (context, expanded, _) {
              final colors = miuix.MiuixTheme.of(context).colors;
              final duration = MotionPrefs.duration(context, expandDuration);
              final curve = MotionPrefs.curve(context, expandCurve);
              final railWidget =
                  nav ??
                  MiuixShellNavigation(
                    current: current,
                    unread: unread,
                    onSelect: onSelect,
                    rail: true,
                    expanded: expanded,
                    tvController: controller,
                    onExitToContent: onExitToContent,
                  );

              return SideRailMarker(
                child: FocusScope(
                node: controller.railScopeNode,
                onFocusChange: (_) => controller.syncExpandedWithFocus(),
                child: AnimatedContainer(
                  key: railContainerKey,
                  width: expanded ? expandedWidth : collapsedWidth,
                  duration: duration,
                  curve: curve,
                  clipBehavior: Clip.hardEdge,
                  decoration: BoxDecoration(
                    color: colors.surface,
                    border: Border(
                      right: BorderSide(
                        color: expanded
                            ? colors.primary.withValues(alpha: 0.35)
                            : colors.dividerLine,
                        width: expanded ? 1 : 0.75,
                      ),
                    ),
                    boxShadow: expanded
                        ? const <BoxShadow>[
                            BoxShadow(
                              color: Color(0x66000000),
                              blurRadius: 24,
                              offset: Offset(6, 0),
                            ),
                          ]
                        : const <BoxShadow>[],
                  ),
                  child: railWidget,
                ),
              ),
              );
            },
          ),
        ),
      ],
    );
  }
}

import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';

import '../../core/device.dart';
import '../../design/icons/app_icons.dart';
import '../../shell.dart' show AppTab;
import '../tokens.dart';
import '../tv/tv_rail_controller.dart';
import '../widgets/app_logo.dart';
import '../widgets/app_menu.dart';
import '../widgets/motion_prefs.dart';

/// The desktop dock exposes all destinations; narrow windows keep secondary
/// destinations in the overflow menu. Interaction and motion are owned by Miuix.
class MiuixShellNavigation extends StatelessWidget {
  const MiuixShellNavigation({
    super.key,
    required this.current,
    required this.unread,
    required this.onSelect,
    this.rail = false,
    this.expanded = false,
    this.tvController,
    this.onExitToContent,
  });

  final AppTab current;
  final int unread;
  final ValueChanged<AppTab> onSelect;
  final bool rail;
  final bool expanded;
  final TvRailController? tvController;
  final VoidCallback? onExitToContent;

  static const _primaryTabs = <AppTab>[
    AppTab.home,
    AppTab.live,
    AppTab.follow,
    AppTab.search,
  ];
  static const _secondaryTabs = <AppTab>[AppTab.cached, AppTab.settings];

  Widget? _badge(AppTab tab) => tab == AppTab.follow && unread > 0
      ? miuix.MiuixBadge(
          child: miuix.MiuixText(
            unread > 99 ? '99+' : '$unread',
            fontSize: FontSizes.cap,
          ),
        )
      : null;

  Future<void> _showMore(BuildContext context, {int itemCount = 1}) async {
    final anchor = context.findRenderObject()! as RenderBox;
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final bounds = Rect.fromPoints(
      anchor.localToGlobal(
        Offset(
          Directionality.of(context) == TextDirection.rtl
              ? 0
              : anchor.size.width * (itemCount - 1) / itemCount,
          0,
        ),
        ancestor: overlay,
      ),
      anchor.localToGlobal(
        Offset(
          Directionality.of(context) == TextDirection.rtl
              ? anchor.size.width / itemCount
              : anchor.size.width,
          anchor.size.height,
        ),
        ancestor: overlay,
      ),
    );
    final selected = await showAppMenu<AppTab>(
      context: context,
      position: RelativeRect.fromRect(bounds, Offset.zero & overlay.size),
      initialValue: _secondaryTabs.contains(current) ? current : null,
      items: [
        for (final tab in _secondaryTabs)
          AppMenuItem(
            value: tab,
            label: tab.label,
            icon: tab.icon(active: tab == current),
          ),
      ],
    );
    if (context.mounted && selected != null) onSelect(selected);
  }

  @override
  Widget build(BuildContext context) {
    if (rail) {
      if (tvController != null || expanded) {
        return _TvNavigationRail(
          current: current,
          unread: unread,
          expanded: expanded,
          onSelect: onSelect,
          tvController: tvController,
          onExitToContent: onExitToContent,
          badgeFor: _badge,
        );
      }

      final colors = miuix.MiuixTheme.of(context).colors;
      return miuix.MiuixNavigationRail(
        key: const ValueKey('shell-navigation-rail'),
        defaultWindowInsetsPadding: false,
        minWidth: Sp.x16 + Sp.x6,
        iconSize: Sp.x6,
        itemVerticalPadding: Sp.x3,
        labelFontSize: FontSizes.cap,
        header: const AppLogo(size: Sp.x8),
        children: [
          for (final tab in AppTab.values)
            _NavigationFocus(
              key: ValueKey('shell-nav-${tab.name}'),
              selected: tab == current,
              onActivate: () => onSelect(tab),
              child: miuix.MiuixCard(
                cornerRadius: Radii.md,
                colors: miuix.MiuixCardColors(
                  color: tab == current
                      ? colors.secondaryContainer
                      : colors.surface,
                  contentColor: colors.onSurface,
                ),
                child: miuix.MiuixNavigationRailItem(
                  selected: tab == current,
                  onPressed: () => onSelect(tab),
                  icon: Icon(
                    tab.icon(active: tab == current),
                    color: tab == current
                        ? miuix.MiuixTheme.of(context).colors.primary
                        : miuix.MiuixTheme.of(
                            context,
                          ).colors.onSurfaceSecondary,
                    size: Sp.x6,
                  ),
                  label: tab.label,
                  badge: _badge(tab),
                ),
              ),
            ),
        ],
      );
    }

    final colors = miuix.MiuixTheme.of(context).colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Sp.x3, 0, Sp.x3, 10),
      child: Align(
        alignment: Alignment.bottomCenter,
        heightFactor: 1,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final minWidth = Device.isTouchOnly
                ? AppTab.values.length * 44.0 + Sp.x2 * 2
                : 440.0;
            final compact = constraints.maxWidth < minWidth;
            final tabs = compact ? _primaryTabs : AppTab.values;
            final secondary = compact && _secondaryTabs.contains(current);
            final selectedIndex = secondary
                ? tabs.length
                : tabs.indexOf(current);
            final itemCount = tabs.length + (compact ? 1 : 0);
            Widget iconFor(AppTab tab) {
              final badge = _badge(tab);
              return Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.center,
                children: [
                  Icon(
                    tab.icon(active: tab == current),
                    color: tab == current
                        ? colors.primary
                        : colors.onSurfaceSecondary,
                    size: Sp.x5,
                  ),
                  if (badge != null)
                    Positioned(top: -Sp.x1, right: -Sp.x1, child: badge),
                ],
              );
            }

            return ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Shortcuts(
                shortcuts: const <ShortcutActivator, Intent>{
                  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                  SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
                  SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
                },
                child: miuix.MiuixGlassNavigationBar(
                  key: const ValueKey('shell-navigation-bar'),
                  height: Sp.x12,
                  selectedIndex: selectedIndex,
                  selectedColor: colors.onSurface,
                  unselectedColor: colors.onSurfaceSecondary,
                  indicatorColor: colors.primary.withValues(alpha: .12),
                  indicatorPressedColor: colors.primary.withValues(alpha: .20),
                  onSelect: (index) {
                    if (index < tabs.length) {
                      onSelect(tabs[index]);
                    } else {
                      _showMore(context, itemCount: itemCount);
                    }
                  },
                  items: [
                    for (final tab in tabs)
                      miuix.MiuixGlassNavigationItem(
                        icon: iconFor(tab),
                        label: tab.label,
                      ),
                    if (compact)
                      miuix.MiuixGlassNavigationItem(
                        icon: Icon(
                          secondary
                              ? current.icon(active: true)
                              : AppIcons.more_horiz,
                          color: secondary
                              ? colors.primary
                              : colors.onSurfaceSecondary,
                          size: Sp.x5,
                        ),
                        label: secondary ? current.label : '更多',
                        isAction: true,
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _TvNavigationRail extends StatefulWidget {
  const _TvNavigationRail({
    required this.current,
    required this.unread,
    required this.expanded,
    required this.onSelect,
    required this.badgeFor,
    this.tvController,
    this.onExitToContent,
  });

  final AppTab current;
  final int unread;
  final bool expanded;
  final ValueChanged<AppTab> onSelect;
  final Widget? Function(AppTab tab) badgeFor;
  final TvRailController? tvController;
  final VoidCallback? onExitToContent;

  @override
  State<_TvNavigationRail> createState() => _TvNavigationRailState();
}

class _TvNavigationRailState extends State<_TvNavigationRail> {
  final Map<AppTab, FocusNode> _nodes = <AppTab, FocusNode>{};

  @override
  void initState() {
    super.initState();
    for (final tab in AppTab.values) {
      final node = FocusNode(debugLabel: 'tv-rail-tab-${tab.name}');
      _nodes[tab] = node;
      widget.tvController?.registerTabNode(tab, node);
    }
  }

  @override
  void didUpdateWidget(covariant _TvNavigationRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.tvController, widget.tvController)) {
      for (final entry in _nodes.entries) {
        oldWidget.tvController?.unregisterTabNode(entry.key, entry.value);
        widget.tvController?.registerTabNode(entry.key, entry.value);
      }
    }
  }

  @override
  void dispose() {
    for (final entry in _nodes.entries) {
      widget.tvController?.unregisterTabNode(entry.key, entry.value);
      entry.value.dispose();
    }
    _nodes.clear();
    super.dispose();
  }

  KeyEventResult _handleTabKey(int index, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.arrowUp) {
      if (index > 0) {
        _nodes[AppTab.values[index - 1]]?.requestFocus();
      }
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.arrowDown) {
      if (index < AppTab.values.length - 1) {
        _nodes[AppTab.values[index + 1]]?.requestFocus();
      }
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.arrowRight) {
      final controller = widget.tvController;
      if (controller != null) {
        controller.exitRailToContent(
          widget.current,
          fallbackPrime: widget.onExitToContent,
        );
      } else {
        widget.onExitToContent?.call();
      }
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.arrowLeft) {
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.gameButtonA) {
      widget.onSelect(AppTab.values[index]);
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final colors = miuix.MiuixTheme.of(context).colors;
    final duration = MotionPrefs.duration(
      context,
      const Duration(milliseconds: 180),
    );
    final curve = MotionPrefs.curve(context, Curves.easeOutCubic);

    return ColoredBox(
      key: const ValueKey('shell-navigation-rail'),
      color: colors.surface,
      child: SafeArea(
        right: false,
        child: LayoutBuilder(
          builder: (context, constraints) {
            // Render expanded labels only once the animated width has enough
            // room so intermediate width frames never trigger RenderFlex overflow.
            final showExpanded =
                widget.expanded && constraints.maxWidth >= 140;
            return Padding(
              padding: const EdgeInsets.symmetric(
                vertical: Sp.x5,
                horizontal: Sp.x2,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _TvRailHeader(expanded: showExpanded),
                  const SizedBox(height: Sp.x5),
                  Expanded(
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var i = 0; i < AppTab.values.length; i++) ...[
                            if (i > 0) const SizedBox(height: Sp.x2),
                            _TvRailTabItem(
                              key: ValueKey('shell-nav-${AppTab.values[i].name}'),
                              tab: AppTab.values[i],
                              focusNode: _nodes[AppTab.values[i]]!,
                              selected: AppTab.values[i] == widget.current,
                              expanded: showExpanded,
                              badge: widget.badgeFor(AppTab.values[i]),
                              duration: duration,
                              curve: curve,
                              onKeyEvent: (_, event) =>
                                  _handleTabKey(i, event),
                              onActivate: () =>
                                  widget.onSelect(AppTab.values[i]),
                              onFocusChanged: (_) =>
                                  widget.tvController?.syncExpandedWithFocus(),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _TvRailHeader extends StatelessWidget {
  const _TvRailHeader({required this.expanded});

  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final colors = miuix.MiuixTheme.of(context).colors;
    return SizedBox(
      height: Sp.x10,
      child: Row(
        mainAxisAlignment: expanded
            ? MainAxisAlignment.start
            : MainAxisAlignment.center,
        children: [
          if (expanded) const SizedBox(width: Sp.x2),
          const AppLogo(size: Sp.x8),
          if (expanded) ...[
            const SizedBox(width: Sp.x3),
            Expanded(
              child: Text(
                '源影',
                maxLines: 1,
                overflow: TextOverflow.fade,
                softWrap: false,
                style: TextStyle(
                  color: colors.onSurface,
                  fontSize: FontSizes.lg,
                  fontWeight: FontWeights.semibold,
                  height: 1.1,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TvRailTabItem extends StatefulWidget {
  const _TvRailTabItem({
    super.key,
    required this.tab,
    required this.focusNode,
    required this.selected,
    required this.expanded,
    required this.badge,
    required this.duration,
    required this.curve,
    required this.onKeyEvent,
    required this.onActivate,
    required this.onFocusChanged,
  });

  final AppTab tab;
  final FocusNode focusNode;
  final bool selected;
  final bool expanded;
  final Widget? badge;
  final Duration duration;
  final Curve curve;
  final FocusOnKeyEventCallback onKeyEvent;
  final VoidCallback onActivate;
  final ValueChanged<bool> onFocusChanged;

  @override
  State<_TvRailTabItem> createState() => _TvRailTabItemState();
}

class _TvRailTabItemState extends State<_TvRailTabItem> {
  bool _focused = false;

  void _handleFocusChange(bool hasFocus) {
    if (_focused != hasFocus) {
      setState(() => _focused = hasFocus);
    }
    widget.onFocusChanged(hasFocus);
  }

  @override
  Widget build(BuildContext context) {
    final colors = miuix.MiuixTheme.of(context).colors;
    final selected = widget.selected;
    final focused = _focused;
    final expanded = widget.expanded;

    final backgroundColor = focused
        ? colors.primary.withValues(alpha: 0.24)
        : selected
        ? colors.secondaryContainer
        : Colors.transparent;
    final borderColor = focused
        ? Color.lerp(colors.primary, Colors.white, 0.38)!
        : selected
        ? colors.primary.withValues(alpha: 0.28)
        : Colors.transparent;
    final iconColor = focused || selected
        ? colors.primary
        : colors.onSurfaceSecondary;
    final labelColor = focused || selected
        ? colors.onSurface
        : colors.onSurfaceSecondary;

    final iconWidget = Icon(
      widget.tab.icon(active: selected || focused),
      color: iconColor,
      size: Sp.x6,
    );

    final badgedIcon = !expanded && widget.badge != null
        ? Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: [
              iconWidget,
              Positioned(top: -Sp.x1, right: -Sp.x2, child: widget.badge!),
            ],
          )
        : iconWidget;

    return Focus(
      focusNode: widget.focusNode,
      onFocusChange: _handleFocusChange,
      onKeyEvent: widget.onKeyEvent,
      child: Semantics(
        button: true,
        selected: selected,
        label: widget.tab.label,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            widget.focusNode.requestFocus();
            widget.onActivate();
          },
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: AnimatedContainer(
              duration: widget.duration,
              curve: widget.curve,
              height: Sp.x12,
              padding: EdgeInsets.symmetric(
                horizontal: expanded ? Sp.x3 : Sp.x1,
              ),
              decoration: BoxDecoration(
                color: backgroundColor,
                borderRadius: Radii.rMd,
                border: Border.all(
                  color: borderColor,
                  width: focused ? 2.2 : 1.0,
                ),
                boxShadow: focused
                    ? <BoxShadow>[
                        BoxShadow(
                          color: colors.primary.withValues(alpha: 0.35),
                          blurRadius: 12,
                          spreadRadius: 0.5,
                        ),
                      ]
                    : const <BoxShadow>[],
              ),
              child: expanded
                  ? Row(
                      children: [
                        badgedIcon,
                        const SizedBox(width: Sp.x3),
                        Expanded(
                          child: Text(
                            widget.tab.label,
                            maxLines: 1,
                            overflow: TextOverflow.fade,
                            softWrap: false,
                            style: TextStyle(
                              color: labelColor,
                              fontSize: FontSizes.base,
                              fontWeight: selected || focused
                                  ? FontWeights.semibold
                                  : FontWeights.regular,
                              height: 1.15,
                            ),
                          ),
                        ),
                        if (widget.badge != null) ...[
                          const SizedBox(width: Sp.x2),
                          widget.badge!,
                        ],
                      ],
                    )
                  : Center(child: badgedIcon),
            ),
          ),
        ),
      ),
    );
  }
}

/// Miuix 1.3.0 navigation uses pointer gestures. Add the application's existing
/// keyboard/remote activation and a visible focus ring without a second tap path.
class _NavigationFocus extends StatefulWidget {
  const _NavigationFocus({
    super.key,
    required this.selected,
    required this.onActivate,
    required this.child,
  });

  final bool selected;
  final VoidCallback onActivate;
  final Widget child;

  @override
  State<_NavigationFocus> createState() => _NavigationFocusState();
}

class _NavigationFocusState extends State<_NavigationFocus> {
  bool _showFocus = false;

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    autofocus: widget.selected,
    onShowFocusHighlight: (show) => setState(() => _showFocus = show),
    mouseCursor: SystemMouseCursors.click,
    shortcuts: const <ShortcutActivator, Intent>{
      SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
      SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
      SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
    },
    actions: <Type, Action<Intent>>{
      ActivateIntent: CallbackAction<ActivateIntent>(
        onInvoke: (_) {
          widget.onActivate();
          return null;
        },
      ),
    },
    child: Container(
      foregroundDecoration: BoxDecoration(
        borderRadius: Radii.rMd,
        border: Border.all(
          width: 2,
          color: _showFocus
              ? miuix.MiuixTheme.of(context).colors.primary
              : Colors.transparent,
        ),
      ),
      child: ExcludeFocus(child: widget.child),
    ),
  );
}

import 'package:flutter/widgets.dart';

import '../../shell.dart' show AppTab;

class TvRailController {
  TvRailController({
    String railDebugLabel = 'tv-side-rail-scope',
    String contentDebugLabel = 'tv-side-rail-content-scope',
  }) : railScopeNode = FocusScopeNode(debugLabel: railDebugLabel),
       contentScopeNode = FocusScopeNode(debugLabel: contentDebugLabel),
       _focusManager = FocusManager.instance {
    _focusManager.addListener(_onPrimaryFocusChanged);
    syncExpandedWithFocus();
  }

  final ValueNotifier<bool> expanded = ValueNotifier<bool>(false);
  final FocusScopeNode railScopeNode;
  final FocusScopeNode contentScopeNode;
  final FocusManager _focusManager;

  final Map<AppTab, FocusNode> _railTabNodes = <AppTab, FocusNode>{};
  final Map<AppTab, FocusNode> _contentFocusByTab = <AppTab, FocusNode>{};
  bool _disposed = false;

  Map<AppTab, FocusNode> get railTabNodes =>
      Map<AppTab, FocusNode>.unmodifiable(_railTabNodes);

  bool get isFocusInRail => isNodeInRail(FocusManager.instance.primaryFocus);

  bool get isFocusInContent =>
      isNodeInContent(FocusManager.instance.primaryFocus);

  bool isNodeInRail(FocusNode? node) {
    if (_disposed || node == null) return false;
    if (identical(node, railScopeNode)) return true;
    for (final tabNode in _railTabNodes.values) {
      if (identical(node, tabNode)) return true;
    }
    return node.ancestors.any((ancestor) => identical(ancestor, railScopeNode));
  }

  bool isNodeInContent(FocusNode? node) {
    if (_disposed || node == null) return false;
    if (identical(node, contentScopeNode)) return true;
    return node.ancestors.any(
      (ancestor) => identical(ancestor, contentScopeNode),
    );
  }

  void registerTabNode(AppTab tab, FocusNode node) {
    if (_disposed) return;
    _railTabNodes[tab] = node;
    syncExpandedWithFocus();
  }

  void unregisterTabNode(AppTab tab, FocusNode node) {
    if (identical(_railTabNodes[tab], node)) {
      _railTabNodes.remove(tab);
    }
  }

  FocusNode? tabNodeFor(AppTab tab) => _railTabNodes[tab];

  FocusNode? rememberedContentFocus(AppTab tab) => _contentFocusByTab[tab];

  void rememberContentFocus(AppTab tab, FocusNode? node) {
    if (_disposed) return;
    if (node == null) {
      _contentFocusByTab.remove(tab);
      return;
    }
    if (isNodeInRail(node) || node is FocusScopeNode) return;
    _contentFocusByTab[tab] = node;
  }

  bool enterRail(AppTab activeTab) {
    if (_disposed) return false;
    final current = FocusManager.instance.primaryFocus;
    if (current != null &&
        !isNodeInRail(current) &&
        current is! FocusScopeNode) {
      rememberContentFocus(activeTab, current);
    }

    final target = _resolveRailTarget(activeTab);
    if (target == null) return false;
    target.requestFocus();
    _setExpanded(true);
    return true;
  }

  bool moveRailFocusBy(int delta, {AppTab? fallbackTab}) {
    if (_disposed || delta == 0) return false;
    const tabs = AppTab.values;
    final current = FocusManager.instance.primaryFocus;
    var index = -1;
    for (var i = 0; i < tabs.length; i++) {
      final node = _railTabNodes[tabs[i]];
      if (node != null && (identical(node, current) || node.hasPrimaryFocus)) {
        index = i;
        break;
      }
    }
    if (index < 0 && fallbackTab != null) {
      index = tabs.indexOf(fallbackTab);
    }
    if (index < 0) index = 0;

    final nextIndex = (index + delta).clamp(0, tabs.length - 1);
    if (nextIndex == index) return false;

    final target = _railTabNodes[tabs[nextIndex]];
    if (!_isFocusableTarget(target)) return false;
    target!.requestFocus();
    _setExpanded(true);
    return true;
  }

  bool exitRailToContent(AppTab activeTab, {VoidCallback? fallbackPrime}) {
    if (_disposed) return false;

    final remembered = _contentFocusByTab[activeTab];
    if (_isRestorableContentNode(remembered)) {
      remembered!.requestFocus();
      _setExpanded(false);
      return true;
    }
    if (remembered != null) {
      _contentFocusByTab.remove(activeTab);
    }

    if (fallbackPrime != null) {
      // Clear rail primary focus before priming so primeFocus treats focus as
      // needing a content target instead of staying on the rail leaf node.
      if (isFocusInRail) {
        contentScopeNode.requestFocus();
      }
      fallbackPrime();
      _setExpanded(false);
      return true;
    }

    final firstContent = _findFirstContentTarget();
    if (firstContent != null) {
      firstContent.requestFocus();
      _setExpanded(false);
      return true;
    }

    if (contentScopeNode.context != null && contentScopeNode.canRequestFocus) {
      contentScopeNode.requestFocus();
      _setExpanded(false);
      return true;
    }

    _setExpanded(false);
    return false;
  }

  void syncExpandedWithFocus() {
    if (_disposed) return;
    _setExpanded(isFocusInRail);
  }

  void _onPrimaryFocusChanged() {
    if (_disposed) return;
    _setExpanded(isFocusInRail);
  }

  void _setExpanded(bool value) {
    if (_disposed || expanded.value == value) return;
    expanded.value = value;
  }

  FocusNode? _resolveRailTarget(AppTab activeTab) {
    final direct = _railTabNodes[activeTab];
    if (_isFocusableTarget(direct)) return direct;
    for (final tab in AppTab.values) {
      final candidate = _railTabNodes[tab];
      if (_isFocusableTarget(candidate)) return candidate;
    }
    return railScopeNode.context != null && railScopeNode.canRequestFocus
        ? railScopeNode
        : null;
  }

  bool _isFocusableTarget(FocusNode? node) =>
      node != null && node.context != null && node.canRequestFocus;

  bool _isRestorableContentNode(FocusNode? node) {
    if (node == null || node is FocusScopeNode) return false;
    if (node.context == null || !node.canRequestFocus) return false;
    if (isNodeInRail(node)) return false;
    if (contentScopeNode.context != null && !isNodeInContent(node)) {
      return false;
    }
    return true;
  }

  FocusNode? _findFirstContentTarget() {
    if (contentScopeNode.context == null) return null;
    for (final node in contentScopeNode.traversalDescendants) {
      if (node is FocusScopeNode) continue;
      if (node.context == null || !node.canRequestFocus || node.skipTraversal) {
        continue;
      }
      if (!isNodeInRail(node)) return node;
    }
    return null;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (identical(_focusManager, FocusManager.instance)) {
      _focusManager.removeListener(_onPrimaryFocusChanged);
    }
    _railTabNodes.clear();
    _contentFocusByTab.clear();
    railScopeNode.dispose();
    contentScopeNode.dispose();
    expanded.dispose();
  }
}

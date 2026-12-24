import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../tokens.dart';

/// Measures the existing episode button's text, padding and border. Keeping
/// geometry separate lets the grid build only nearby buttons, while preserving
/// Wrap's natural widths and multiline titles.
class EpisodeWrapLayoutCache {
  Object? _environment;
  final _sizes = <(String, bool), Size>{};
  List<(String, bool)> _items = [];
  EpisodeWrapLayout? _layout;

  EpisodeWrapLayout layoutFor(
    BuildContext context,
    double width,
    List<(String, bool)> items,
  ) {
    final defaults = DefaultTextStyle.of(context);
    final direction = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final bold = MediaQuery.boldTextOf(context);
    final locale = Localizations.maybeLocaleOf(context);
    final environment = (
      width,
      defaults.style,
      defaults.textHeightBehavior,
      defaults.textWidthBasis,
      direction,
      scaler,
      bold,
      locale,
    );
    if (_environment != environment) {
      _environment = environment;
      _sizes.clear();
      _layout = null;
    }
    if (_layout != null && listEquals(items, _items)) return _layout!;
    _items = List.of(items);
    final wanted = items.toSet();
    _sizes.removeWhere((key, _) => !wanted.contains(key));
    TextStyle styleFor(FontWeight weight) => defaults.style.merge(
      TextStyle(fontSize: FontSizes.sm, fontWeight: weight),
    );
    final regular = styleFor(bold ? FontWeight.bold : FontWeight.w400);
    final selected = bold ? regular : styleFor(FontWeight.w600);
    TextPainter? painter;

    // Each title still gets its exact paragraph layout. Reuse the measuring
    // object and resolved styles across cache misses on a cold catalogue.
    Size measure(String title, bool active) {
      final measurement = painter ??= TextPainter(
        textAlign: TextAlign.center,
        textDirection: direction,
        textScaler: scaler,
        locale: locale,
        textHeightBehavior: defaults.textHeightBehavior,
        textWidthBasis: defaults.textWidthBasis,
      );
      final border = active ? 4.0 : 2.0;
      final horizontal = Sp.x3 * 2 + border;
      measurement.text = TextSpan(
        text: title,
        style: active ? selected : regular,
      );
      measurement.layout(maxWidth: math.max(0, width - horizontal));
      return Size(
        (measurement.width + horizontal).clamp(math.min(64, width), width),
        measurement.height + Sp.x2 * 2 + border,
      );
    }

    try {
      final sizes = [
        for (final (title, active) in items)
          _sizes.putIfAbsent((title, active), () => measure(title, active)),
      ];
      return _layout = EpisodeWrapLayout(sizes, width, direction);
    } finally {
      painter?.dispose();
    }
  }
}

class EpisodeWrapLayout extends SliverGridLayout {
  EpisodeWrapLayout(List<Size> sizes, double width, TextDirection direction) {
    var x = 0.0;
    var y = 0.0;
    var rowHeight = 0.0;
    var first = 0;
    for (var i = 0; i < sizes.length; i++) {
      final size = sizes[i];
      if (i > first && x + size.width > width + precisionErrorTolerance) {
        _rows.add((first: first, last: i - 1, top: y, bottom: y + rowHeight));
        y += rowHeight + Sp.x2;
        first = i;
        x = 0;
        rowHeight = 0;
      }
      _geometry.add(
        SliverGridGeometry(
          scrollOffset: y,
          crossAxisOffset: direction == TextDirection.rtl
              ? width - x - size.width
              : x,
          mainAxisExtent: size.height,
          crossAxisExtent: size.width,
        ),
      );
      x += size.width + Sp.x2;
      rowHeight = math.max(rowHeight, size.height);
    }
    if (sizes.isNotEmpty) {
      _rows.add((
        first: first,
        last: sizes.length - 1,
        top: y,
        bottom: y + rowHeight,
      ));
    }
  }

  final _geometry = <SliverGridGeometry>[];
  final _rows = <({int first, int last, double top, double bottom})>[];

  @override
  int getMinChildIndexForScrollOffset(double scrollOffset) {
    if (_rows.isEmpty) return 0;
    var low = 0;
    var high = _rows.length - 1;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (_rows[middle].bottom < scrollOffset) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return _rows[low].first;
  }

  @override
  int getMaxChildIndexForScrollOffset(double scrollOffset) {
    if (_rows.isEmpty) return 0;
    var low = 0;
    var high = _rows.length - 1;
    while (low < high) {
      final middle = (low + high + 1) ~/ 2;
      if (_rows[middle].top > scrollOffset) {
        high = middle - 1;
      } else {
        low = middle;
      }
    }
    return _rows[low].last;
  }

  @override
  SliverGridGeometry getGeometryForChildIndex(int index) => _geometry[index];

  @override
  double computeMaxScrollOffset(int childCount) {
    if (childCount <= 0 || _rows.isEmpty) return 0.0;
    if (childCount >= _geometry.length) return _rows.last.bottom;
    // Earlier rows end before this row begins; only a partial last row needs
    // inspection. A later item may be taller than the last included tile.
    final last = _geometry[childCount - 1];
    var end = last.trailingScrollOffset;
    for (var i = childCount - 2; i >= 0; i--) {
      final tile = _geometry[i];
      if (tile.scrollOffset != last.scrollOffset) break;
      end = math.max(end, tile.trailingScrollOffset);
    }
    return end;
  }
}

class EpisodeWrapDelegate extends SliverGridDelegate {
  const EpisodeWrapDelegate(this.layout);

  final EpisodeWrapLayout layout;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) => layout;

  @override
  bool shouldRelayout(EpisodeWrapDelegate oldDelegate) =>
      !identical(layout, oldDelegate.layout);
}

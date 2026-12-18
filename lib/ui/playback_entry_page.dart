import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/playback_entry_timing.dart';
import 'app_scaffold.dart';
import 'tokens.dart';
import 'widgets/app_page_header.dart';
import 'widgets/miuix_controls.dart' as ui;

/// Keeps one route alive from the first click through resume lookup and playback.
class PlaybackEntryPage {
  PlaybackEntryPage(
    this.navigator, {
    required VoidCallback onClosed,
    EntryTimingAttempt? timing,
  }) {
    route = MaterialPageRoute<void>(
      builder: (context) => ValueListenableBuilder<WidgetBuilder?>(
        valueListenable: _content,
        builder: (context, builder, _) {
          if (builder != null) return builder(context);
          final loading = _LoadingPage(
            onCancel: () {
              close();
            },
          );
          return timing?.observeFrame('waitingBuilt', loading) ?? loading;
        },
      ),
    );
    navigator.push(route).whenComplete(onClosed);
    timing?.observeRoute(route);
    // The pop future completes before the outgoing animation is unmounted.
    route.completed.whenComplete(_content.dispose);
  }

  final NavigatorState navigator;
  final _content = ValueNotifier<WidgetBuilder?>(null);
  late final MaterialPageRoute<void> route;

  bool get isActive => route.isActive;

  void show(WidgetBuilder builder) {
    if (isActive) _content.value = builder;
  }

  bool close() {
    if (!isActive) return false;
    final wasCurrent = route.isCurrent;
    if (wasCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
    return wasCurrent;
  }
}

class _LoadingPage extends StatelessWidget {
  const _LoadingPage({required this.onCancel});

  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) => Focus(
    autofocus: true,
    onKeyEvent: (_, event) {
      if (event is KeyDownEvent &&
          (event.logicalKey == LogicalKeyboardKey.escape ||
              event.logicalKey == LogicalKeyboardKey.goBack)) {
        onCancel();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    },
    child: AppScaffold(
      header: SafeArea(
        bottom: false,
        child: Padding(
          padding: Layout.horizontalInsetOf(context),
          child: AppPageHeader(title: '打开作品', onBack: onCancel),
        ),
      ),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(Sp.x6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ui.CircularProgressIndicator(),
              const SizedBox(height: Sp.x4),
              Semantics(liveRegion: true, child: const Text('正在读取播放信息…')),
              const SizedBox(height: Sp.x4),
              ui.OutlinedButton(onPressed: onCancel, child: const Text('取消打开')),
            ],
          ),
        ),
      ),
    ),
  );
}

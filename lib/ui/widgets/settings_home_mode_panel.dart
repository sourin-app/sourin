import 'package:material_ui/material_ui.dart';

import '../../core/home_click_action.dart';
import '../../core/home_mode.dart';
import '../tokens.dart';
import 'settings_kit.dart';

class SettingsHomeModePanel extends StatelessWidget {
  const SettingsHomeModePanel({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<HomeLayoutMode>(
    valueListenable: HomeModeStore.current,
    builder: (context, mode, _) {
      return ValueListenableBuilder<HomeClickAction>(
        valueListenable: HomeClickActionStore.current,
        builder: (context, clickAction, _) {
          final colors = Theme.of(context).colorScheme;
          return SettingsBlock(
            title: '首页与点击行为',
            children: [
              SettingsGestureChoice<HomeLayoutMode>(
                key: const ValueKey<String>('settings-home-mode-choice'),
                label: '首页布局',
                options: HomeLayoutMode.values,
                value: mode,
                labelOf: (m) => m.label,
                onChanged: HomeModeStore.set,
              ),
              const SizedBox(height: Sp.x2),
              Text(
                mode.description,
                key: const ValueKey<String>('settings-home-mode-description'),
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  height: 1.45,
                  letterSpacing: 0,
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: Sp.x4),
              Divider(
                height: 1,
                thickness: 1,
                color: colors.outlineVariant.withValues(alpha: 0.45),
              ),
              const SizedBox(height: Sp.x4),
              SettingsGestureChoice<HomeClickAction>(
                key: const ValueKey<String>('settings-home-click-action-choice'),
                label: '点击作品行为',
                options: HomeClickAction.values,
                value: clickAction,
                labelOf: (a) => a.label,
                onChanged: HomeClickActionStore.set,
              ),
              const SizedBox(height: Sp.x2),
              Text(
                clickAction.description,
                key: const ValueKey<String>(
                  'settings-home-click-action-description',
                ),
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  height: 1.45,
                  letterSpacing: 0,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          );
        },
      );
    },
  );
}

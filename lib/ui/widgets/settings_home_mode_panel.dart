import 'package:material_ui/material_ui.dart';

import '../../core/home_mode.dart';
import '../tokens.dart';
import 'settings_kit.dart';

class SettingsHomeModePanel extends StatelessWidget {
  const SettingsHomeModePanel({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<HomeLayoutMode>(
    valueListenable: HomeModeStore.current,
    builder: (context, mode, _) {
      final colors = Theme.of(context).colorScheme;
      return SettingsBlock(
        title: '首页模式',
        children: [
          SettingsGestureChoice<HomeLayoutMode>(
            key: const ValueKey<String>('settings-home-mode-choice'),
            label: '布局与点击方式',
            options: HomeLayoutMode.values,
            value: mode,
            labelOf: (m) => m.label,
            onChanged: HomeModeStore.set,
          ),
          const SizedBox(height: Sp.x3),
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
        ],
      );
    },
  );
}

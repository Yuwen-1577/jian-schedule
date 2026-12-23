import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart';
import '../../providers/settings_provider.dart';
import '../../theme/app_theme.dart';
import '../../utils/constants.dart';
import 'settings_widgets.dart';

class ThemeSection extends StatelessWidget {
  const ThemeSection({super.key});

  void _pickCustomSeedColor(BuildContext context, SettingsProvider settings) {
    Color pickerColor = settings.seedColor;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('选择主题色'),
        content: SingleChildScrollView(
          child: ColorPicker(
            pickerColor: pickerColor,
            onColorChanged: (color) => pickerColor = color,
            enableAlpha: false,
            hexInputBar: true,
            labelTypes: const [],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () {
              settings.setSeedColor(pickerColor);
              Navigator.pop(ctx);
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle(title: '主题设置'),
        Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: SegmentedButton<ThemeMode>(
              segments: const [
                ButtonSegment(
                  value: ThemeMode.light,
                  icon: Icon(Icons.light_mode, size: 18),
                  label: Text('浅色'),
                ),
                ButtonSegment(
                  value: ThemeMode.dark,
                  icon: Icon(Icons.dark_mode, size: 18),
                  label: Text('深色'),
                ),
                ButtonSegment(
                  value: ThemeMode.system,
                  icon: Icon(Icons.settings_brightness, size: 18),
                  label: Text('跟随系统'),
                ),
              ],
              selected: {settings.themeMode},
              onSelectionChanged: (v) => settings.setThemeMode(v.first),
            ),
          ),
        ),
        const SizedBox(height: 20),
        const SectionTitle(title: '排版字体风格'),
        Card(
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              for (int i = 0; i < AppFontPreset.values.length; i++) ...[
                if (i > 0) const Divider(height: 1),
                Builder(
                  builder: (context) {
                    final preset = AppFontPreset.values[i];
                    final selected = settings.fontPreset == preset;
                    final cs = Theme.of(context).colorScheme;
                    return ListTile(
                      dense: true,
                      selected: selected,
                      leading: Icon(
                        selected
                            ? Icons.radio_button_checked
                            : Icons.radio_button_off,
                        size: 20,
                        color: selected ? cs.primary : cs.onSurfaceVariant,
                      ),
                      title: Text(
                        preset.label,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                          fontFamily: preset == AppFontPreset.editorialSerif
                              ? AppTypography.cjkSerifFont
                              : AppTypography.fontFamilyFor(preset),
                          fontFamilyFallback: AppTypography.fallbackFor(preset),
                        ),
                      ),
                      subtitle: Text(
                        preset.subtitle,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      onTap: () => settings.setFontPreset(preset),
                    );
                  },
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 20),
        const SectionTitle(title: '主题色'),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Builder(
                  builder: (context) {
                    const defaultTerracotta = Color(0xFFC6613F);
                    final allSeeds = <Color>[
                      defaultTerracotta,
                      ...seedColors.where(
                        (c) => c.toARGB32() != defaultTerracotta.toARGB32(),
                      ),
                    ];
                    return Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        for (int i = 0; i < allSeeds.length; i++)
                          Builder(
                            builder: (_) {
                              final color = allSeeds[i];
                              final selected =
                                  settings.seedColor.toARGB32() ==
                                  color.toARGB32();
                              return Semantics(
                                button: true,
                                selected: selected,
                                label: i == 0 ? '默认赤陶暖棕' : '主题色 ${i + 1}',
                                child: InkResponse(
                                  onTap: () => settings.setSeedColor(color),
                                  radius: 24,
                                  child: Container(
                                    width: 48,
                                    height: 48,
                                    decoration: BoxDecoration(
                                      color: color,
                                      shape: BoxShape.circle,
                                      border: selected
                                          ? Border.all(
                                              color: Theme.of(
                                                context,
                                              ).colorScheme.onSurface,
                                              width: 3,
                                            )
                                          : null,
                                      boxShadow: [
                                        if (selected)
                                          BoxShadow(
                                            color: color.withValues(alpha: 0.4),
                                            blurRadius: 8,
                                          ),
                                      ],
                                    ),
                                    child: selected
                                        ? Icon(
                                            Icons.check,
                                            color: isDarkColor(color.toARGB32())
                                                ? Colors.white
                                                : Colors.black,
                                            size: 20,
                                          )
                                        : null,
                                  ),
                                ),
                              );
                            },
                          ),
                        // 自定义颜色按钮
                        Semantics(
                          button: true,
                          selected: !allSeeds.any(
                            (color) =>
                                color.toARGB32() ==
                                settings.seedColor.toARGB32(),
                          ),
                          label: '自定义主题色',
                          child: InkResponse(
                            onTap: () =>
                                _pickCustomSeedColor(context, settings),
                            radius: 24,
                            child: Container(
                              width: 48,
                              height: 48,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: Theme.of(context).colorScheme.outline,
                                  width: 1.5,
                                ),
                              ),
                              child: Icon(
                                Icons.palette,
                                size: 20,
                                color: Theme.of(context).colorScheme.onSurface,
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
      ],
    );
  }
}

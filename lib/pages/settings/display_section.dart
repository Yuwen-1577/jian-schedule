import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/settings_provider.dart';
import 'settings_widgets.dart';

class DisplaySection extends StatelessWidget {
  const DisplaySection({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle(title: '显示设置'),
        Card(
          child: Column(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.weekend),
                title: const Text('显示周末'),
                subtitle: Text(settings.showWeekends ? '显示周六、周日' : '仅显示周一至周五'),
                value: settings.showWeekends,
                onChanged: (v) => settings.setShowWeekends(v),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
      ],
    );
  }
}

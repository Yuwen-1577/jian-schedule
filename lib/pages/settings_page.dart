import 'package:flutter/material.dart';
import '../theme/responsive.dart';
import 'desktop/desktop_settings_view.dart';
import 'settings/semester_section.dart';
import 'settings/display_section.dart';
import 'settings/notification_section.dart';
import 'settings/theme_section.dart';
import 'settings/data_section.dart';
import 'settings/ocr_config_section.dart';
import 'settings/about_section.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, this.initialTab = DesktopSettingsTab.general});

  final DesktopSettingsTab initialTab;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  @override
  Widget build(BuildContext context) {
    // Windows 横屏绝不拉伸手机列表：直接切两栏桌面偏好设置
    if (isDesktopLayout(MediaQuery.sizeOf(context).width)) {
      return Scaffold(
        body: DesktopSettingsView(
          initialTab: widget.initialTab,
          onClose: () => Navigator.of(context).maybePop(),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: const [
          SemesterSection(),
          DisplaySection(),
          NotificationSection(),
          ThemeSection(),
          DataSection(),
          OcrConfigSection(),
          AboutSection(),
        ],
      ),
    );
  }
}

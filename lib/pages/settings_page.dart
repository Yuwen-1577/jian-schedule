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
  final _semesterKey = GlobalKey();
  final _appearanceKey = GlobalKey();
  final _dataKey = GlobalKey();
  final _aiKey = GlobalKey();
  final _aboutKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    if (widget.initialTab != DesktopSettingsTab.general) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || isDesktopSize(MediaQuery.sizeOf(context))) return;
        final targetKey = switch (widget.initialTab) {
          DesktopSettingsTab.appearance => _appearanceKey,
          DesktopSettingsTab.data => _dataKey,
          DesktopSettingsTab.ai => _aiKey,
          DesktopSettingsTab.about => _aboutKey,
          DesktopSettingsTab.general ||
          DesktopSettingsTab.timetable ||
          DesktopSettingsTab.semesters => _semesterKey,
        };
        final ctx = targetKey.currentContext;
        if (ctx != null) {
          Scrollable.ensureVisible(
            ctx,
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
          );
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // Windows 横屏绝不拉伸手机列表：直接切两栏桌面偏好设置
    if (isDesktopSize(MediaQuery.sizeOf(context))) {
      return Scaffold(
        body: DesktopSettingsView(
          initialTab: widget.initialTab,
          onClose: () => Navigator.of(context).maybePop(),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            KeyedSubtree(key: _semesterKey, child: const SemesterSection()),
            const DisplaySection(),
            const NotificationSection(),
            KeyedSubtree(key: _appearanceKey, child: const ThemeSection()),
            KeyedSubtree(key: _dataKey, child: const DataSection()),
            KeyedSubtree(key: _aiKey, child: const OcrConfigSection()),
            KeyedSubtree(key: _aboutKey, child: const AboutSection()),
          ],
        ),
      ),
    );
  }
}

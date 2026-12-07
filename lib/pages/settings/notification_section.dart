import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../providers/settings_provider.dart';
import '../../services/desktop_reminder_scheduler.dart';
import '../../services/notification_service.dart';
import '../../widgets/app_toast.dart';
import 'settings_widgets.dart';

class NotificationSection extends StatelessWidget {
  const NotificationSection({super.key});

  @override
  Widget build(BuildContext context) {
    final isWindows = NotificationService.isWindowsDesktop;
    final settings = isWindows ? context.watch<SettingsProvider>() : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle(title: '通知与提醒'),
        Card(
          child: Column(
            children: [
              if (isWindows && settings != null) ...[
                SwitchListTile(
                  secondary: const Icon(Icons.notifications_active_outlined),
                  title: const Text('Windows 桌面本地提醒'),
                  subtitle: const Text('课前与 DDL / 考试到点自动发送系统通知'),
                  value: settings.desktopRemindersEnabled,
                  onChanged: settings.setDesktopRemindersEnabled,
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.minimize_outlined),
                  title: const Text('关闭窗口时最小化到托盘'),
                  subtitle: const Text('隐藏到右下角托盘保持后台提醒'),
                  value: settings.minimizeToTray,
                  onChanged: settings.setMinimizeToTray,
                ),
                const Divider(height: 1),
                ValueListenableBuilder<List<ScheduledReminderItem>>(
                  valueListenable:
                      NotificationService().upcomingRemindersListenable,
                  builder: (context, items, _) {
                    final next = items.isNotEmpty ? items.first : null;
                    final subtitle = next == null
                        ? '当前暂无待触发提醒'
                        : '已排期 ${items.length} 条 · 下一条 '
                              '${DateFormat('M/d HH:mm').format(next.fireAt)}';
                    return ListTile(
                      leading: const Icon(Icons.schedule_send_outlined),
                      title: const Text('测试桌面提醒'),
                      subtitle: Text(
                        subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: OutlinedButton(
                        onPressed: () async {
                          final ok = await NotificationService()
                              .sendTestNotification();
                          if (!context.mounted) return;
                          AppToast.show(
                            context,
                            ok ? '已发送测试提醒' : '当前环境不支持桌面通知',
                            isError: !ok,
                          );
                        },
                        child: const Text('测试'),
                      ),
                    );
                  },
                ),
                const Divider(height: 1),
              ],
              ListTile(
                leading: const Icon(Icons.notifications_outlined),
                title: const Text('课程与 DDL 提醒规则'),
                subtitle: const Text('在课程编辑页或 DDL 弹窗中独立设置提前提醒时间'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  showDialog(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: const Text('课程与 DDL 提醒说明'),
                      content: const Text(
                        '每门课程和每条 DDL/考试都可独立设置提前提醒时间。\n\n'
                        'Windows 桌面端支持在应用运行或最小化到托盘时自动触发系统通知；'
                        'Android 端会自动调度系统本地通知。',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('知道了'),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
      ],
    );
  }
}

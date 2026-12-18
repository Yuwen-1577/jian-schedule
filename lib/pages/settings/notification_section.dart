import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../providers/settings_provider.dart';
import '../../services/desktop_reminder_scheduler.dart';
import '../../services/notification_service.dart';
import '../../theme/app_theme.dart';
import '../../widgets/app_toast.dart';
import 'settings_widgets.dart';

class NotificationSection extends StatefulWidget {
  const NotificationSection({super.key});

  @override
  State<NotificationSection> createState() => _NotificationSectionState();
}

class _NotificationSectionState extends State<NotificationSection> {
  bool? _mobilePermGranted;
  bool _checkingPerm = false;
  bool _sendingTest = false;

  @override
  void initState() {
    super.initState();
    if (!NotificationService.isWindowsDesktop &&
        NotificationService.isSupportedPlatform) {
      _refreshPermissionState();
    }
  }

  Future<void> _refreshPermissionState() async {
    if (_checkingPerm) return;
    setState(() => _checkingPerm = true);
    try {
      final svc = NotificationService();
      if (!svc.isInitialized) {
        await svc.initialize(requestPermissionsImmediately: false);
      }
      final enabled = await svc.areNotificationsEnabled();
      if (!mounted) return;
      setState(() {
        _mobilePermGranted = enabled;
        _checkingPerm = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _checkingPerm = false);
    }
  }

  Future<void> _requestMobilePermission() async {
    final granted = await NotificationService().requestPermissions();
    await _refreshPermissionState();
    if (!mounted) return;
    AppToast.show(
      context,
      granted ? '通知权限已开启' : '未获得系统通知权限，请在系统设置中为简课表开启通知',
      isError: !granted,
    );
  }

  Future<void> _sendTest() async {
    if (_sendingTest) return;
    setState(() => _sendingTest = true);
    try {
      final ok = await NotificationService().sendTestNotification();
      if (!mounted) return;
      AppToast.show(
        context,
        ok ? '已发送测试提醒' : '发送失败，请先检查系统通知权限',
        isError: !ok,
      );
    } finally {
      if (mounted) setState(() => _sendingTest = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isWindows = NotificationService.isWindowsDesktop;
    final settings = isWindows ? context.watch<SettingsProvider>() : null;
    final ws = WorkspaceColors.of(context);
    final scheduleErr = NotificationService().lastScheduleError;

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
                        onPressed: _sendingTest ? null : _sendTest,
                        child: Text(_sendingTest ? '发送中' : '测试'),
                      ),
                    );
                  },
                ),
                const Divider(height: 1),
              ] else if (NotificationService.isSupportedPlatform) ...[
                ListTile(
                  leading: Icon(
                    _mobilePermGranted == true
                        ? Icons.notifications_active_outlined
                        : Icons.notifications_off_outlined,
                    color: _mobilePermGranted == true ? ws.done : ws.exam,
                  ),
                  title: const Text('系统通知权限状态'),
                  subtitle: Text(
                    _checkingPerm
                        ? '正在检查系统通知权限…'
                        : _mobilePermGranted == true
                        ? '已开启 · 课前与 DDL 到点将自动推送通知'
                        : '未开启 · 开启后方可接收上课前与考试提醒',
                  ),
                  trailing: _mobilePermGranted == true
                      ? OutlinedButton(
                          onPressed: _sendingTest ? null : _sendTest,
                          child: Text(_sendingTest ? '发送中' : '测试'),
                        )
                      : FilledButton.tonal(
                          onPressed: _requestMobilePermission,
                          child: const Text('去开启'),
                        ),
                ),
                if (scheduleErr != null && scheduleErr.isNotEmpty) ...[
                  const Divider(height: 1),
                  ListTile(
                    leading: Icon(Icons.warning_amber_rounded, color: ws.exam),
                    title: const Text('最近一次排程提示'),
                    subtitle: Text(
                      scheduleErr,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                const Divider(height: 1),
              ],
              ListTile(
                leading: const Icon(Icons.notifications_outlined),
                title: const Text('课程与 DDL 提醒规则'),
                subtitle: const Text('在课程编辑页或 DDL 弹窗中独立设置提前提醒时间'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  showDialog<void>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: const Text('课程与 DDL 提醒说明'),
                      content: const Text(
                        '每门课程和每条 DDL/考试都可独立设置提前提醒时间。\n\n'
                        'Windows 桌面端支持在应用运行或最小化到托盘时自动触发系统通知；'
                        'Android 端会自动调度系统本地通知，点击通知可直接跳转对应课程或待办。',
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

import 'dart:io';

import 'package:flutter/foundation.dart';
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
  const NotificationSection({
    super.key,
    @visibleForTesting this.forceAndroidForTest,
    @visibleForTesting this.initialNotificationGrantedForTest,
    @visibleForTesting this.initialExactAlarmGrantedForTest,
  });

  final bool? forceAndroidForTest;
  final bool? initialNotificationGrantedForTest;
  final bool? initialExactAlarmGrantedForTest;

  @override
  State<NotificationSection> createState() => _NotificationSectionState();
}

class _NotificationSectionState extends State<NotificationSection>
    with WidgetsBindingObserver {
  bool? _mobilePermGranted;
  bool? _exactAlarmGranted;
  bool _checkingPerm = false;
  bool _sendingTest = false;

  bool get _isAndroidMobile =>
      widget.forceAndroidForTest ?? (!kIsWeb && Platform.isAndroid);

  bool get _isWindows => widget.forceAndroidForTest == true
      ? false
      : NotificationService.isWindowsDesktop;

  bool get _isSupportedMobile => widget.forceAndroidForTest == true
      ? true
      : NotificationService.isSupportedPlatform;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _mobilePermGranted = widget.initialNotificationGrantedForTest;
    _exactAlarmGranted = widget.initialExactAlarmGrantedForTest;
    if (!_isWindows &&
        _isSupportedMobile &&
        widget.initialNotificationGrantedForTest == null &&
        widget.initialExactAlarmGrantedForTest == null) {
      _refreshPermissionState();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        !_isWindows &&
        _isSupportedMobile &&
        widget.initialNotificationGrantedForTest == null) {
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
      final exact = _isAndroidMobile
          ? await svc.canScheduleExactAlarms()
          : true;
      if (!mounted) return;
      setState(() {
        _mobilePermGranted = enabled;
        _exactAlarmGranted = exact;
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
      granted ? '通知权限已开启' : '未获得系统通知权限，可点击「打开系统通知设置」手动开启',
      isError: !granted,
    );
  }

  Future<void> _openSystemNotificationSettings() async {
    final opened = await NotificationService().openSystemNotificationSettings();
    if (!mounted || opened) return;
    AppToast.show(
      context,
      '无法自动跳转系统设置，请在系统「设置 → 应用管理 → 简课表 → 通知」中开启',
      isError: true,
    );
  }

  Future<void> _requestExactAlarmPermission() async {
    final svc = NotificationService();
    final granted = await svc.requestExactAlarmsPermission();
    await _refreshPermissionState();
    if (!mounted) return;
    if (granted || _exactAlarmGranted == true) {
      AppToast.show(context, '精确课前闹钟权限已开启');
      return;
    }
    final opened = await svc.openExactAlarmSettings();
    if (!mounted || opened) return;
    AppToast.show(
      context,
      '请在系统「应用信息 → 闹钟和提醒」中为简课表开启精确闹钟权限',
      isError: true,
    );
  }

  Future<void> _openExactAlarmSettings() async {
    final opened = await NotificationService().openExactAlarmSettings();
    if (!mounted || opened) return;
    AppToast.show(
      context,
      '无法自动跳转闹钟设置，请在系统「设置 → 应用管理 → 简课表 → 闹钟和提醒」中开启',
      isError: true,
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
    final isWindows = _isWindows;
    final settings = isWindows ? context.watch<SettingsProvider>() : null;
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final scheduleErr = NotificationService().lastScheduleError;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle(title: '通知与提醒'),
        Card(
          clipBehavior: Clip.antiAlias,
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
              ] else if (_isSupportedMobile) ...[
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
                      : (_isAndroidMobile
                            ? null
                            : FilledButton.tonal(
                                onPressed: _requestMobilePermission,
                                child: const Text('去开启'),
                              )),
                ),
                if (_isAndroidMobile && _mobilePermGranted != true)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          FilledButton.tonal(
                            onPressed: _requestMobilePermission,
                            child: const Text('申请通知权限'),
                          ),
                          OutlinedButton.icon(
                            onPressed: _openSystemNotificationSettings,
                            icon: const Icon(Icons.settings_outlined, size: 16),
                            label: const Text('打开系统通知设置'),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (_isAndroidMobile) ...[
                  const Divider(height: 1),
                  ListTile(
                    leading: Icon(
                      _exactAlarmGranted == true
                          ? Icons.alarm_on_outlined
                          : Icons.alarm_off_outlined,
                      color: _exactAlarmGranted == true ? ws.done : ws.exam,
                    ),
                    title: const Text('精确课前闹钟权限'),
                    subtitle: Text(
                      _checkingPerm
                          ? '正在检查精确闹钟权限…'
                          : _exactAlarmGranted == true
                          ? '已授权 · 课前与考试将按准确时间准点提醒'
                          : '未授权 · 当前降级为非精确提醒，可能被系统延迟推送',
                    ),
                    trailing: _exactAlarmGranted == true
                        ? TextButton(
                            onPressed: _openExactAlarmSettings,
                            child: const Text('系统设置'),
                          )
                        : null,
                  ),
                  if (_exactAlarmGranted != true)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilledButton.tonal(
                              onPressed: _requestExactAlarmPermission,
                              child: const Text('开启精确闹钟'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _openExactAlarmSettings,
                              icon: const Icon(
                                Icons.open_in_new_rounded,
                                size: 16,
                              ),
                              label: const Text('打开系统闹钟设置'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  const Divider(height: 1),
                  ExpansionTile(
                    shape: const Border(),
                    collapsedShape: const Border(),
                    leading: Icon(Icons.battery_saver_outlined, color: cs.primary),
                    title: const Text(
                      '收不到提醒？查看国产系统保活指引',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                    ),
                    subtitle: Text(
                      'HyperOS / ColorOS / OriginOS / HarmonyOS 防杀后台设置',
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                    childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                    expandedCrossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _KeepAliveRomGuide(
                        onOpenNotificationSettings:
                            _openSystemNotificationSettings,
                      ),
                    ],
                  ),
                ],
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

class _KeepAliveRomGuide extends StatelessWidget {
  const _KeepAliveRomGuide({required this.onOpenNotificationSettings});

  final VoidCallback onOpenNotificationSettings;

  static const List<(String, String)> _romGuides = [
    (
      '小米 HyperOS / MIUI',
      '应用信息 → 开启「自启动」→ 省电策略选「无限制」→ 通知管理开启锁屏与悬浮通知。',
    ),
    (
      'OPPO / 一加 / 真我 ColorOS',
      '应用信息 → 耗电管理开启「允许自启动」与「允许完全后台行为」→ 通知管理开启锁屏通知。',
    ),
    (
      'vivo / iQOO OriginOS',
      '应用信息 → 电池 → 后台耗电管理选「允许后台高耗电」→ 权限开启「自启动」与锁屏显示。',
    ),
    (
      '华为 HarmonyOS / 荣耀 MagicOS',
      '设置 → 应用启动管理 → 关闭简课表「自动管理」，手动开启「允许自启动 + 允许后台活动」→ 开启锁屏通知。',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: ws.sidebarBg,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: ws.subtleBorder, width: 0.75),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '核心三步：允许自启动 + 电池无限制 + 开启锁屏通知',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(height: 8),
              for (int i = 0; i < _romGuides.length; i++) ...[
                if (i > 0) const SizedBox(height: 6),
                Text.rich(
                  TextSpan(
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.45,
                      color: cs.onSurfaceVariant,
                    ),
                    children: [
                      TextSpan(
                        text: '${_romGuides[i].$1}：',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface,
                        ),
                      ),
                      TextSpan(text: _romGuides[i].$2),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          onPressed: onOpenNotificationSettings,
          icon: const Icon(Icons.notifications_outlined, size: 16),
          label: const Text('打开系统通知设置'),
        ),
      ],
    );
  }
}

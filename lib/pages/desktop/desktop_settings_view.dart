import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart';
import 'package:intl/intl.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';

import '../../models/schedule_set.dart';
import '../../models/time_slot.dart';
import '../../providers/cloud_sync_provider.dart';
import '../../providers/schedule_provider.dart';
import '../../providers/settings_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../services/ai_gateway_service.dart';
import '../../services/desktop_reminder_scheduler.dart';
import '../../services/ics_export_service.dart';
import '../../services/ics_import_helper.dart';
import '../../services/notification_service.dart';
import '../../services/schedule_backup_file_service.dart';
import '../../services/schedule_data_validator.dart';
import '../../services/server_contracts.dart';
import '../../services/tabular_schedule_import_helper.dart';
import '../../services/user_file_save_service.dart';
import '../../services/wakeup_bin_import_helper.dart';
import '../../theme/app_theme.dart';
import '../../utils/constants.dart';
import '../../utils/provider_extensions.dart';
import '../../utils/time_utils.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/desktop_window_bar.dart';
import '../../widgets/motion_widgets.dart';
import '../../widgets/restore_points_dialog.dart';
import '../../widgets/server_health_dialog.dart';
import '../../widgets/sync_conflicts_dialog.dart';
import '../workspace/account_auth_dialog.dart';

/// 桌面端设置分类（Claude Desktop / Linear 两栏偏好设置逻辑，与手机设置页完全解耦）。
enum DesktopSettingsTab {
  general('常规与学期', Icons.tune_outlined),
  appearance('外观与主题', Icons.palette_outlined),
  timetable('上课时间表', Icons.schedule_outlined),
  semesters('学期管理', Icons.layers_outlined),
  data('数据与备份', Icons.folder_zip_outlined),
  ai('AI 与云同步', Icons.auto_awesome_outlined),
  about('关于简课表', Icons.info_outline);

  const DesktopSettingsTab(this.label, this.icon);
  final String label;
  final IconData icon;
}

/// Windows 横屏专属两栏偏好设置工作台（嵌在主壳右侧，不推全屏返回页，不把开关拉到 1200px 远处）。
class DesktopSettingsView extends StatefulWidget {
  const DesktopSettingsView({
    super.key,
    this.initialTab = DesktopSettingsTab.general,
    this.onClose,
    this.onOpenAiAssistant,
  });

  final DesktopSettingsTab initialTab;
  final VoidCallback? onClose;
  final VoidCallback? onOpenAiAssistant;

  @override
  State<DesktopSettingsView> createState() => _DesktopSettingsViewState();
}

class _DesktopSettingsViewState extends State<DesktopSettingsView> {
  late DesktopSettingsTab _tab;
  int _previousTabIndex = 0;
  bool _timetableDirty = false;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
    _previousTabIndex = _tab.index;
  }

  @override
  void didUpdateWidget(covariant DesktopSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTab != widget.initialTab) {
      _previousTabIndex = _tab.index;
      _tab = widget.initialTab;
    }
  }

  Future<bool> _confirmLeaveDirtyTimetable() async {
    if (_tab != DesktopSettingsTab.timetable || !_timetableDirty) return true;
    final leave = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('有未保存的时间表修改'),
        content: const Text('离开当前页面将丢弃尚未保存的作息时间修改，是否继续？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('继续编辑'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('放弃修改'),
          ),
        ],
      ),
    );
    if (leave == true && mounted) {
      setState(() => _timetableDirty = false);
      return true;
    }
    return false;
  }

  Future<void> _selectTab(DesktopSettingsTab next) async {
    if (next == _tab) return;
    if (!await _confirmLeaveDirtyTimetable() || !mounted) return;
    setState(() {
      _previousTabIndex = _tab.index;
      _tab = next;
    });
  }

  Future<void> _handleClose() async {
    if (!await _confirmLeaveDirtyTimetable() || !mounted) return;
    widget.onClose?.call();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);

    return Column(
      children: [
        // 统一 44px 融合式桌面顶栏（可拖拽 + Windows 11 窗口控制键）
        DesktopHeaderBar(
          leading: [
            const Text(
              '设置',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            const SizedBox(width: Gap.sm),
            Text(
              _tab.label,
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            ),
          ],
          trailing: [
            if (widget.onClose != null)
              TextButton.icon(
                onPressed: _handleClose,
                icon: const Icon(Icons.arrow_back, size: 15),
                label: const Text('返回工作台'),
              ),
          ],
        ),

        // 水平两栏：左 192px 分类导航 + 右 640px 聚焦表单区（Claude Desktop 经典构图）
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                width: 192,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 14,
                ),
                decoration: BoxDecoration(
                  color: cs.surface,
                  border: Border(
                    right: BorderSide(color: ws.subtleBorder, width: 0.75),
                  ),
                ),
                // UI-07：短窗口或放大字体下左侧导航支持垂直滚动，杜绝溢出
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                    for (final item in DesktopSettingsTab.values)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: SpringTapScale(
                          pressedScale: 0.985,
                          child: AnimatedContainer(
                            duration: AppMotion.duration(
                              context,
                              AppMotion.fastEffectsDuration,
                            ),
                            curve: AppMotion.fastEffectsCurve,
                            decoration: BoxDecoration(
                              color: _tab == item
                                  ? cs.onSurface.withValues(alpha: 0.08)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(7),
                            ),
                            child: Material(
                              color: Colors.transparent,
                              borderRadius: BorderRadius.circular(7),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(7),
                                onTap: () => _selectTab(item),
                                child: SizedBox(
                                  height: 32,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(
                                          item.icon,
                                          size: 16,
                                          color: _tab == item
                                              ? cs.primary
                                              : cs.onSurfaceVariant,
                                        ),
                                        const SizedBox(width: 9),
                                        Text(
                                          item.label,
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: _tab == item
                                                ? FontWeight.w600
                                                : FontWeight.w500,
                                            color: _tab == item
                                                ? cs.onSurface
                                                : cs.onSurface.withValues(
                                                    alpha: 0.85,
                                                  ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                  ),
                ),
              ),

              Expanded(
                child: SharedAxisSwitcher(
                  reverse: _tab.index < _previousTabIndex,
                  child: SingleChildScrollView(
                    key: ValueKey(_tab),
                    padding: const EdgeInsets.fromLTRB(36, 28, 36, 48),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 620),
                        child: switch (_tab) {
                          DesktopSettingsTab.general => const _GeneralPane(),
                          DesktopSettingsTab.appearance =>
                            const _AppearancePane(),
                          DesktopSettingsTab.timetable => _TimetablePane(
                            onDirtyChanged: (dirty) {
                              if (mounted && _timetableDirty != dirty) {
                                setState(() => _timetableDirty = dirty);
                              }
                            },
                          ),
                          DesktopSettingsTab.semesters =>
                            const _SemestersPane(),
                          DesktopSettingsTab.data => _DataPane(
                            onOpenAiAssistant: widget.onOpenAiAssistant,
                          ),
                          DesktopSettingsTab.ai => const _AiAndSyncPane(),
                          DesktopSettingsTab.about => const _AboutPane(),
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ── 通用桌面偏好行（左标签说明，右紧凑控件，绝不在 1280px 屏幕左右失联） ──

class _PaneHeader extends StatelessWidget {
  const _PaneHeader({required this.title, required this.subtitle});

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: AppTypography.displayStyle(
            fontSize: 19,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.3,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          subtitle,
          style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 20),
      ],
    );
  }
}

class _PrefGroup extends StatelessWidget {
  const _PrefGroup({required this.children, this.title});

  final String? title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (title != null) ...[
          Text(
            title!,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
        ],
        Container(
          decoration: BoxDecoration(
            color: ws.cardBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: ws.subtleBorder, width: 0.75),
          ),
          child: Column(
            children: [
              for (int i = 0; i < children.length; i++) ...[
                if (i > 0) Divider(color: ws.subtleBorder),
                children[i],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _PrefRow extends StatelessWidget {
  const _PrefRow({
    required this.title,
    this.subtitle,
    required this.trailing,
    this.destructive = false,
  });

  final String title;
  final String? subtitle;
  final Widget trailing;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: destructive ? cs.error : cs.onSurface,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 16),
          trailing,
        ],
      ),
    );
  }
}

// ── 1. 常规与学期 ─────────────────────────────────────────

class _GeneralPane extends StatelessWidget {
  const _GeneralPane();

  Future<void> _pickSemesterStart(
    BuildContext context,
    ScheduleProvider provider,
  ) async {
    final date = await showDatePicker(
      context: context,
      initialDate: provider.semesterStart,
      firstDate: DateTime(2020),
      lastDate: DateTime(2035),
    );
    if (date == null || !context.mounted) return;
    final normalized = normalizeSemesterStart(date);
    await provider.setSemesterStart(normalized);
    if (!context.mounted) return;
    await context.read<SettingsProvider>().markSemesterStartConfirmed(true);
    if (!context.mounted) return;
    AppToast.show(
      context,
      normalized == date
          ? '已更新开学日期为 ${normalized.year}年${normalized.month}月${normalized.day}日'
          : '已自动对齐至周一：${normalized.year}年${normalized.month}月${normalized.day}日',
    );
  }

  @override
  Widget build(BuildContext context) {
    final schedule = context.watch<ScheduleProvider>();
    final settings = context.watch<SettingsProvider>();
    final cs = Theme.of(context).colorScheme;
    final start = schedule.semesterStart;
    final week = schedule.actualTeachingWeek;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _PaneHeader(
          title: '常规与学期',
          subtitle: '设置当前学期的开学起始日、周课表显示范围与提醒偏好。',
        ),
        _PrefGroup(
          title: '当前学期（${schedule.activeSet?.name ?? '默认课表'}）',
          children: [
            _PrefRow(
              title: '第一教学周周一',
              subtitle: '以此为基准自动推算所有教学周和当前进度',
              trailing: OutlinedButton.icon(
                onPressed: () => _pickSemesterStart(context, schedule),
                icon: const Icon(Icons.calendar_today_outlined, size: 14),
                label: Text(
                  '${start.year}-${start.month.toString().padLeft(2, '0')}-${start.day.toString().padLeft(2, '0')}',
                  style: const TextStyle(fontFeatures: tabularFigureFeatures),
                ),
              ),
            ),
            _PrefRow(
              title: '当前教学周',
              subtitle: '根据今天与开学周一自动计算',
              trailing: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  week == null ? '假期 / 学期外' : '第 $week 周',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: cs.primary,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        _PrefGroup(
          title: NotificationService.isWindowsDesktop ? '视图与桌面提醒' : '视图与本地提醒',
          children: [
            _PrefRow(
              title: '在周课表中显示周末',
              subtitle: settings.showWeekends ? '当前显示周一至周日（7 列）' : '当前仅显示工作日（5 列）',
              trailing: _DesktopToggleSwitch(
                value: settings.showWeekends,
                onChanged: settings.setShowWeekends,
                semanticLabel: '在周课表中显示周末',
              ),
            ),
            if (NotificationService.isWindowsDesktop) ...[
              _PrefRow(
                title: 'Windows 桌面本地提醒',
                subtitle: settings.desktopRemindersEnabled
                    ? '已启用：到点通过系统通知提醒课前安排与 DDL / 考试（可在课程或待办中分别设置提前分钟数）'
                    : '已暂停：桌面端将不再弹出课前与 DDL 提醒',
                trailing: _DesktopToggleSwitch(
                  value: settings.desktopRemindersEnabled,
                  onChanged: settings.setDesktopRemindersEnabled,
                  semanticLabel: 'Windows 桌面本地提醒',
                ),
              ),
              _PrefRow(
                title: '关闭窗口时最小化到系统托盘',
                subtitle: settings.minimizeToTray
                    ? '点击右上角关闭会隐藏到右下角托盘继续保持提醒，右键托盘图标可彻底退出'
                    : '点击右上角关闭将直接退出应用（如需关闭窗口后继续触发课前与 DDL 提醒，可开启此项）',
                trailing: _DesktopToggleSwitch(
                  value: settings.minimizeToTray,
                  onChanged: settings.setMinimizeToTray,
                  semanticLabel: '关闭窗口时最小化到系统托盘',
                ),
              ),
            ],
            ValueListenableBuilder<List<ScheduledReminderItem>>(
              valueListenable:
                  NotificationService().upcomingRemindersListenable,
              builder: (context, items, _) {
                final next = items.isNotEmpty ? items.first : null;
                final nextSummary = next == null
                    ? '当前暂无待触发的课前或 DDL 提醒'
                    : '共 ${items.length} 条已排期 · 下一条：'
                          '${DateFormat('M/d HH:mm').format(next.fireAt)} '
                          '${next.title}';
                return _PrefRow(
                  title: '即将触发的提醒',
                  subtitle: nextSummary,
                  trailing: NotificationService.isWindowsDesktop
                      ? OutlinedButton.icon(
                          onPressed: () async {
                            final ok = await NotificationService()
                                .sendTestNotification();
                            if (!context.mounted) return;
                            AppToast.show(
                              context,
                              ok
                                  ? '已发送 Windows 测试提醒，请留意右下角通知'
                                  : '当前环境不支持原生桌面通知',
                              isError: !ok,
                            );
                          },
                          icon: const Icon(
                            Icons.notifications_active_outlined,
                            size: 14,
                          ),
                          label: const Text('测试提醒'),
                        )
                      : Text(
                          '系统通知调度',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                );
              },
            ),
          ],
        ),
        if (!kIsWeb && Platform.isAndroid) ...[
          const SizedBox(height: 20),
          const _AndroidReminderPermissionsGroup(),
        ],
      ],
    );
  }
}

class _AndroidReminderPermissionsGroup extends StatefulWidget {
  const _AndroidReminderPermissionsGroup();

  @override
  State<_AndroidReminderPermissionsGroup> createState() =>
      _AndroidReminderPermissionsGroupState();
}

class _AndroidReminderPermissionsGroupState
    extends State<_AndroidReminderPermissionsGroup>
    with WidgetsBindingObserver {
  bool? _notifGranted;
  bool? _exactGranted;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refresh();
    }
  }

  Future<void> _refresh() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      final svc = NotificationService();
      if (!svc.isInitialized) {
        await svc.initialize(requestPermissionsImmediately: false);
      }
      final notif = await svc.areNotificationsEnabled();
      final exact = await svc.canScheduleExactAlarms();
      if (!mounted) return;
      setState(() {
        _notifGranted = notif;
        _exactGranted = exact;
        _checking = false;
      });
    } catch (_) {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return _PrefGroup(
      title: 'Android 提醒权限与保活',
      children: [
        _PrefRow(
          title: '系统通知权限',
          subtitle: _checking
              ? '正在检查系统通知权限…'
              : _notifGranted == true
              ? '已开启 · 课前与 DDL 到点将自动推送通知'
              : '未开启 · 建议申请权限或直接前往系统通知设置开启',
          trailing: _notifGranted == true
              ? OutlinedButton(
                  onPressed: () async {
                    final ok = await NotificationService().sendTestNotification();
                    if (!context.mounted) return;
                    AppToast.show(
                      context,
                      ok ? '已发送测试提醒' : '发送失败，请检查系统通知权限',
                      isError: !ok,
                    );
                  },
                  child: const Text('测试提醒'),
                )
              : Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    FilledButton.tonal(
                      onPressed: () async {
                        final ok =
                            await NotificationService().requestPermissions();
                        await _refresh();
                        if (!context.mounted) return;
                        AppToast.show(
                          context,
                          ok
                              ? '通知权限已开启'
                              : '未获得系统通知权限，可点击「打开系统通知设置」手动开启',
                          isError: !ok,
                        );
                      },
                      child: const Text('去开启'),
                    ),
                    OutlinedButton(
                      onPressed: () async {
                        final opened = await NotificationService()
                            .openSystemNotificationSettings();
                        if (!context.mounted || opened) return;
                        AppToast.show(
                          context,
                          '无法自动跳转，请在系统应用设置中为简课表开启通知',
                          isError: true,
                        );
                      },
                      child: const Text('打开系统通知设置'),
                    ),
                  ],
                ),
        ),
        _PrefRow(
          title: '精确课前闹钟权限',
          subtitle: _checking
              ? '正在检查精确闹钟权限…'
              : _exactGranted == true
              ? '已授权 · 课前与考试将按准确时间准点提醒'
              : '未授权 · 当前降级为非精确提醒，可能被系统延迟推送',
          trailing: _exactGranted == true
              ? TextButton(
                  onPressed: () =>
                      NotificationService().openExactAlarmSettings(),
                  child: const Text('系统设置'),
                )
              : Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    FilledButton.tonal(
                      onPressed: () async {
                        final svc = NotificationService();
                        final ok = await svc.requestExactAlarmsPermission();
                        await _refresh();
                        if (!context.mounted) return;
                        if (ok || _exactGranted == true) {
                          AppToast.show(context, '精确课前闹钟权限已开启');
                          return;
                        }
                        await svc.openExactAlarmSettings();
                      },
                      child: const Text('开启精确闹钟'),
                    ),
                    OutlinedButton(
                      onPressed: () =>
                          NotificationService().openExactAlarmSettings(),
                      child: const Text('打开系统闹钟设置'),
                    ),
                  ],
                ),
        ),
        ExpansionTile(
          shape: const Border(),
          collapsedShape: const Border(),
          tilePadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          title: const Text(
            '收不到提醒？查看国产系统保活指引',
            style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500),
          ),
          subtitle: Text(
            'HyperOS / ColorOS / OriginOS / HarmonyOS 防杀后台设置',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: ws.sidebarBg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: ws.subtleBorder, width: 0.75),
              ),
              child: Text(
                '核心三步：允许自启动 + 电池无限制 + 开启锁屏通知\n'
                '• 小米 HyperOS / MIUI：应用信息 → 自启动（开启）→ 省电策略选「无限制」→ 开启锁屏与悬浮通知。\n'
                '• OPPO / 一加 ColorOS：应用信息 → 耗电管理开启「允许自启动」与「允许完全后台行为」→ 开启锁屏通知。\n'
                '• vivo / iQOO OriginOS：应用信息 → 电池选「允许后台高耗电」→ 权限开启「自启动」与锁屏显示。\n'
                '• 华为 HarmonyOS / 荣耀 MagicOS：设置 → 应用启动管理 → 关闭自动管理并开启自启动与后台活动 → 开启锁屏通知。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

// ── 2. 外观与主题（三张视觉预览卡 + 紧凑色点，绝非拉伸手机卡片） ──

class _AppearancePane extends StatelessWidget {
  const _AppearancePane();

  void _pickCustomColor(BuildContext context, SettingsProvider settings) {
    var picked = settings.seedColor;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('自定义主题色'),
        content: SingleChildScrollView(
          child: ColorPicker(
            pickerColor: picked,
            onColorChanged: (c) => picked = c,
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
          FilledButton(
            onPressed: () {
              settings.setSeedColor(picked);
              Navigator.pop(ctx);
            },
            child: const Text('应用'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _PaneHeader(
          title: '外观与主题',
          subtitle: '定制浅色暖纸、深色炭墨模式以及全局强调色。',
        ),
        Text(
          '界面模式',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: _ThemePreviewTile(
                label: '浅色暖纸',
                selected: settings.themeMode == ThemeMode.light,
                canvasColor: const Color(0xFFFAF9F6),
                sidebarColor: const Color(0xFFF3F1EB),
                accentColor: settings.seedColor,
                onTap: () => settings.setThemeMode(ThemeMode.light),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _ThemePreviewTile(
                label: '深色炭墨',
                selected: settings.themeMode == ThemeMode.dark,
                canvasColor: const Color(0xFF141413),
                sidebarColor: const Color(0xFF1E1E1C),
                accentColor: settings.seedColor,
                onTap: () => settings.setThemeMode(ThemeMode.dark),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _ThemePreviewTile(
                label: '跟随系统',
                selected: settings.themeMode == ThemeMode.system,
                canvasColor: const Color(0xFFFAF9F6),
                sidebarColor: const Color(0xFF1E1E1C),
                accentColor: settings.seedColor,
                onTap: () => settings.setThemeMode(ThemeMode.system),
              ),
            ),
          ],
        ),
        const SizedBox(height: 24),
        Text(
          '排版字体风格',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 10),
        _PrefGroup(
          children: [
            for (final preset in AppFontPreset.values)
              InkWell(
                onTap: () => settings.setFontPreset(preset),
                borderRadius: BorderRadius.circular(10),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              preset.label,
                              style: TextStyle(
                                fontFamily: preset == AppFontPreset.editorialSerif
                                    ? AppTypography.cjkSerifFont
                                    : AppTypography.fontFamilyFor(preset),
                                fontFamilyFallback:
                                    preset == AppFontPreset.editorialSerif
                                    ? AppTypography.editorialDisplayFallback
                                    : AppTypography.fallbackFor(preset),
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: settings.fontPreset == preset
                                    ? cs.primary
                                    : cs.onSurface,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              preset.subtitle,
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      AnimatedSwitcher(
                        duration: AppMotion.duration(
                          context,
                          AppMotion.fastEffectsDuration,
                        ),
                        child: settings.fontPreset == preset
                            ? Icon(
                                Icons.check_circle_rounded,
                                key: ValueKey('sel_${preset.id}'),
                                size: 18,
                                color: cs.primary,
                              )
                            : Icon(
                                Icons.radio_button_unchecked,
                                key: ValueKey('unsel_${preset.id}'),
                                size: 18,
                                color: cs.onSurfaceVariant.withValues(
                                  alpha: 0.45,
                                ),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 24),
        Text(
          '强调色',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 10),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: ws.cardBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: ws.subtleBorder, width: 0.75),
          ),
          child: Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              // 简课表默认暖陶土色置首
              for (final entry in [
                const Color(0xFFC6613F),
                ...seedColors.where((c) => c.toARGB32() != 0xFFC6613F),
              ].indexed)
                Builder(
                  builder: (_) {
                    final idx = entry.$1;
                    final color = entry.$2;
                    final selected =
                        settings.seedColor.toARGB32() == color.toARGB32();
                    return Semantics(
                      button: true,
                      selected: selected,
                      label: idx == 0 ? '默认赤陶暖棕' : '强调色 ${idx + 1}',
                      child: InkWell(
                        onTap: () => settings.setSeedColor(color),
                        customBorder: const CircleBorder(),
                        child: Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            color: color,
                            shape: BoxShape.circle,
                            border: selected
                                ? Border.all(color: cs.onSurface, width: 2)
                                : null,
                          ),
                          child: selected
                              ? Icon(
                                  Icons.check,
                                  size: 14,
                                  color: isDarkColor(color.toARGB32())
                                      ? Colors.white
                                      : Colors.black,
                                )
                              : null,
                        ),
                      ),
                    );
                  },
                ),
              Semantics(
                button: true,
                label: '自定义强调色',
                child: Tooltip(
                  message: '自定义颜色',
                  child: InkWell(
                    onTap: () => _pickCustomColor(context, settings),
                    customBorder: const CircleBorder(),
                    child: Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: cs.outline, width: 1.2),
                      ),
                      child: Icon(
                        Icons.colorize,
                        size: 14,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ThemePreviewTile extends StatelessWidget {
  const _ThemePreviewTile({
    required this.label,
    required this.selected,
    required this.canvasColor,
    required this.sidebarColor,
    required this.accentColor,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Color canvasColor;
  final Color sidebarColor;
  final Color accentColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: ws.cardBg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected ? cs.primary : ws.subtleBorder,
            width: selected ? 1.5 : 0.75,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: Container(
                height: 62,
                decoration: BoxDecoration(
                  color: canvasColor,
                  border: Border.all(color: ws.subtleBorder, width: 0.5),
                ),
                child: Row(
                  children: [
                    Container(width: 32, color: sidebarColor),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              width: 48,
                              height: 6,
                              decoration: BoxDecoration(
                                color: accentColor,
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Container(
                              width: 72,
                              height: 5,
                              decoration: BoxDecoration(
                                color: Colors.grey.withValues(alpha: 0.35),
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Container(
                              width: 56,
                              height: 5,
                              decoration: BoxDecoration(
                                color: Colors.grey.withValues(alpha: 0.25),
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? cs.primary : cs.onSurface,
                  ),
                ),
                const Spacer(),
                if (selected)
                  Icon(Icons.check_circle, size: 15, color: cs.primary),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ── 3. 上课时间表（桌面内联编辑表，不再推整页） ────────────────

class _TimetablePane extends StatefulWidget {
  const _TimetablePane({this.onDirtyChanged});

  final ValueChanged<bool>? onDirtyChanged;

  @override
  State<_TimetablePane> createState() => _TimetablePaneState();
}

class _TimetablePaneState extends State<_TimetablePane> {
  late List<TimeSlot> _slots;
  String _boundSetId = '';
  bool _dirty = false;
  bool _saving = false;

  void _setDirty(bool value) {
    _dirty = value;
    widget.onDirtyChanged?.call(value);
  }

  @override
  void initState() {
    super.initState();
    _syncFromProvider(context.read<ScheduleProvider>());
  }

  void _syncFromProvider(ScheduleProvider provider) {
    _boundSetId = provider.activeSetId;
    _slots = provider.timeSlots
        .map(
          (s) => TimeSlot(
            period: s.period,
            startTime: s.startTime,
            endTime: s.endTime,
          ),
        )
        .toList();
    _setDirty(false);
  }

  Future<void> _resetToDefaults() async {
    if (_saving) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复默认作息时间'),
        content: const Text('将当前学期的作息时间重置为默认 12 节模板，点击「保存更改」后生效。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('恢复默认'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _slots = defaultTimeSlots
          .map(
            (s) => TimeSlot(
              period: s.period,
              startTime: s.startTime,
              endTime: s.endTime,
            ),
          )
          .toList();
      _setDirty(true);
    });
  }

  Future<void> _pickTime(int index, bool isStart) async {
    if (_saving) return;
    final raw = isStart ? _slots[index].startTime : _slots[index].endTime;
    final parts = raw.split(':');
    final hour = (parts.length == 2 ? int.tryParse(parts[0]) : null) ?? 8;
    final minute = (parts.length == 2 ? int.tryParse(parts[1]) : null) ?? 0;
    final initial = TimeOfDay(
      hour: hour.clamp(0, 23),
      minute: minute.clamp(0, 59),
    );
    final picked = await showTimePicker(context: context, initialTime: initial);
    if (picked == null || !mounted) return;
    final formatted =
        '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
    setState(() {
      if (isStart) {
        _slots[index].startTime = formatted;
      } else {
        _slots[index].endTime = formatted;
      }
      _setDirty(true);
    });
  }

  void _addSlot() {
    if (_saving) return;
    final nextPeriod = _slots.isEmpty ? 1 : _slots.last.period + 1;
    var start = '08:00';
    var end = '08:45';
    if (_slots.isNotEmpty) {
      final lastEnd = TimeUtils.parseMinutes(_slots.last.endTime);
      // 与移动端 TimeSettingPage 保持一致：严守 23:59 上限，避免倒退重叠或生成非法 "24:xx"
      const maxMinuteOfDay = 23 * 60 + 59;
      if (lastEnd >= maxMinuteOfDay - 15) {
        AppToast.show(context, '最后一节已接近 23:59，无法继续追加时间段', isError: true);
        return;
      }
      final sMin = (lastEnd + 10).clamp(0, maxMinuteOfDay - 1);
      final eMin = (sMin + 45).clamp(sMin + 1, maxMinuteOfDay);
      start =
          '${(sMin ~/ 60).toString().padLeft(2, '0')}:${(sMin % 60).toString().padLeft(2, '0')}';
      end =
          '${(eMin ~/ 60).toString().padLeft(2, '0')}:${(eMin % 60).toString().padLeft(2, '0')}';
    }
    setState(() {
      _slots.add(TimeSlot(period: nextPeriod, startTime: start, endTime: end));
      _setDirty(true);
    });
  }

  void _removeSlot(int index) {
    if (_saving || _slots.length <= 1) return;
    setState(() {
      _slots.removeAt(index);
      for (int i = 0; i < _slots.length; i++) {
        _slots[i].period = i + 1;
      }
      _setDirty(true);
    });
  }

  Future<void> _save() async {
    int? prevEnd;
    for (final slot in _slots) {
      final start = TimeUtils.parseMinutes(slot.startTime);
      final end = TimeUtils.parseMinutes(slot.endTime);
      if (end <= start) {
        AppToast.show(context, '第 ${slot.period} 节下课时间必须晚于上课时间', isError: true);
        return;
      }
      if (prevEnd != null && start < prevEnd) {
        AppToast.show(context, '第 ${slot.period} 节与前一节时间重叠', isError: true);
        return;
      }
      prevEnd = end;
    }
    setState(() => _saving = true);
    try {
      await context.read<ScheduleProvider>().saveTimeSlots(
        _slots,
        semesterId: _boundSetId,
      );
      if (!mounted) return;
      setState(() => _setDirty(false));
      AppToast.show(context, '上课时间表已保存');
    } on ScheduleDataValidationException catch (e) {
      if (mounted) AppToast.show(context, e.message, isError: true);
    } catch (e) {
      if (mounted) AppToast.show(context, '保存失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ScheduleProvider>();
    if (provider.activeSetId != _boundSetId) {
      // 切换学期时自动重新绑定新学期时间表，避免把旧学期草稿误写到新学期（P1-15）
      _syncFromProvider(provider);
    }
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Expanded(
              child: _PaneHeader(
                title: '上课时间表',
                subtitle: '配置每节课的起止时间，周课表与实时进度横幅会自动同步。',
              ),
            ),
            TextButton(
              onPressed: _saving ? null : _resetToDefaults,
              child: const Text('恢复默认'),
            ),
            const SizedBox(width: 6),
            OutlinedButton.icon(
              onPressed: _addSlot,
              icon: const Icon(Icons.add, size: 15),
              label: const Text('新增节次'),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: (!_dirty || _saving) ? null : _save,
              child: Text(_saving ? '保存中…' : '保存更改'),
            ),
          ],
        ),
        Container(
          decoration: BoxDecoration(
            color: ws.cardBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: ws.subtleBorder, width: 0.75),
          ),
          child: Column(
            children: [
              for (int i = 0; i < _slots.length; i++) ...[
                if (i > 0) Divider(color: ws.subtleBorder),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 7,
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 68,
                        child: Text(
                          '第 ${_slots[i].period} 节',
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            fontFeatures: tabularFigureFeatures,
                          ),
                        ),
                      ),
                      OutlinedButton(
                        onPressed: () => _pickTime(i, true),
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(76, 30),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                        child: Text(
                          _slots[i].startTime,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontFeatures: tabularFigureFeatures,
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: Text(
                          '—',
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                      ),
                      OutlinedButton(
                        onPressed: () => _pickTime(i, false),
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(76, 30),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                        child: Text(
                          _slots[i].endTime,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontFeatures: tabularFigureFeatures,
                          ),
                        ),
                      ),
                      const Spacer(),
                      if (_slots.length > 1)
                        IconButton(
                          tooltip: '删除此节',
                          visualDensity: VisualDensity.compact,
                          iconSize: 16,
                          color: cs.onSurfaceVariant,
                          icon: const Icon(Icons.close),
                          onPressed: () => _removeSlot(i),
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

// ── 4. 学期管理 ──────────────────────────────────────────

class _SemestersPane extends StatelessWidget {
  const _SemestersPane();

  Future<void> _createSet(
    BuildContext context,
    ScheduleProvider provider,
  ) async {
    final ctrl = TextEditingController(
      text: '新学期 ${provider.scheduleSets.length + 1}',
    );
    var selectedStart = normalizeSemesterStart(DateTime.now());
    var selectedMaxWeeks = provider.maxWeeks.clamp(1, maxAllowedSemesterWeeks);
    // UI-03 + UI-05：Hosted controller + 支持新建时配置开学日期与总周数
    final res =
        await showDialog<({String name, DateTime start, int maxWeeks})>(
          context: context,
          builder: (ctx) => OwnedControllersScope(
            controllers: [ctrl],
            builder: (ctx) => StatefulBuilder(
              builder: (ctx, setDialogState) => AlertDialog(
                title: const Text('新建学期课表'),
                content: SizedBox(
                  width: 360,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: ctrl,
                        autofocus: true,
                        decoration: const InputDecoration(labelText: '学期名称'),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          const Text('开学日期', style: TextStyle(fontSize: 13)),
                          const Spacer(),
                          OutlinedButton(
                            onPressed: () async {
                              final picked = await showDatePicker(
                                context: ctx,
                                initialDate: selectedStart,
                                firstDate: DateTime(2020, 1, 1),
                                lastDate: DateTime(2035, 12, 31),
                              );
                              if (picked != null) {
                                setDialogState(
                                  () => selectedStart =
                                      normalizeSemesterStart(picked),
                                );
                              }
                            },
                            child: Text(
                              DateFormat('yyyy-MM-dd').format(selectedStart),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          const Text('学期总周数', style: TextStyle(fontSize: 13)),
                          const Spacer(),
                          DropdownButton<int>(
                            value: selectedMaxWeeks,
                            items: [
                              for (var w = 1; w <= maxAllowedSemesterWeeks; w++)
                                DropdownMenuItem(value: w, child: Text('$w 周')),
                            ],
                            onChanged: (v) {
                              if (v != null) {
                                setDialogState(() => selectedMaxWeeks = v);
                              }
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, null),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, (
                      name: ctrl.text.trim(),
                      start: selectedStart,
                      maxWeeks: selectedMaxWeeks,
                    )),
                    child: const Text('创建'),
                  ),
                ],
              ),
            ),
          ),
        );
    if (res != null && res.name.isNotEmpty) {
      final created = await provider.createSet(
        res.name,
        semesterStart: res.start,
        maxWeeks: res.maxWeeks,
      );
      await provider.switchSet(created.id);
      if (context.mounted) AppToast.show(context, '已创建并切换到「${res.name}」');
    }
  }

  Future<void> _renameSet(
    BuildContext context,
    ScheduleProvider provider,
    ScheduleSet set,
  ) async {
    final ctrl = TextEditingController(text: set.name);
    var selectedStart = normalizeSemesterStart(set.semesterStart);
    var selectedMaxWeeks = set.maxWeeks.clamp(1, maxAllowedSemesterWeeks);
    final res =
        await showDialog<({String name, DateTime start, int maxWeeks})>(
          context: context,
          builder: (ctx) => OwnedControllersScope(
            controllers: [ctrl],
            builder: (ctx) => StatefulBuilder(
              builder: (ctx, setDialogState) => AlertDialog(
                title: const Text('编辑学期信息'),
                content: SizedBox(
                  width: 360,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: ctrl,
                        autofocus: true,
                        decoration: const InputDecoration(labelText: '学期名称'),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          const Text('开学日期', style: TextStyle(fontSize: 13)),
                          const Spacer(),
                          OutlinedButton(
                            onPressed: () async {
                              final picked = await showDatePicker(
                                context: ctx,
                                initialDate: selectedStart,
                                firstDate: DateTime(2020, 1, 1),
                                lastDate: DateTime(2035, 12, 31),
                              );
                              if (picked != null) {
                                setDialogState(
                                  () => selectedStart =
                                      normalizeSemesterStart(picked),
                                );
                              }
                            },
                            child: Text(
                              DateFormat('yyyy-MM-dd').format(selectedStart),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          const Text('学期总周数', style: TextStyle(fontSize: 13)),
                          const Spacer(),
                          DropdownButton<int>(
                            value: selectedMaxWeeks,
                            items: [
                              for (var w = 1; w <= maxAllowedSemesterWeeks; w++)
                                DropdownMenuItem(value: w, child: Text('$w 周')),
                            ],
                            onChanged: (v) {
                              if (v != null) {
                                setDialogState(() => selectedMaxWeeks = v);
                              }
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, null),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, (
                      name: ctrl.text.trim(),
                      start: selectedStart,
                      maxWeeks: selectedMaxWeeks,
                    )),
                    child: const Text('保存'),
                  ),
                ],
              ),
            ),
          ),
        );
    if (res != null && res.name.isNotEmpty) {
      if (res.name != set.name) {
        await provider.renameSet(set.id, res.name);
      }
      if (set.id == provider.activeSetId) {
        if (res.start != normalizeSemesterStart(set.semesterStart)) {
          await provider.setSemesterStart(res.start);
        }
        if (res.maxWeeks != set.maxWeeks) {
          await provider.setMaxWeeks(res.maxWeeks);
        }
      } else if (res.start != normalizeSemesterStart(set.semesterStart) ||
          res.maxWeeks != set.maxWeeks) {
        await provider.updateScheduleSetMeta(
          set.copyWith(semesterStart: res.start, maxWeeks: res.maxWeeks),
        );
      }
      if (context.mounted) AppToast.show(context, '已更新学期「${res.name}」');
    }
  }

  Future<void> _deleteSet(
    BuildContext context,
    ScheduleProvider provider,
    ScheduleSet set,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除学期'),
        content: Text('确定删除「${set.name}」及其所有排课数据吗？此操作不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await provider.deleteSet(set.id);
      if (context.mounted) AppToast.show(context, '已删除「${set.name}」');
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ScheduleProvider>();
    final cs = Theme.of(context).colorScheme;
    final sets = provider.scheduleSets;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Expanded(
              child: _PaneHeader(
                title: '学期管理',
                subtitle: '每个学期拥有独立的课程、速记、题库与开学起始日。',
              ),
            ),
            FilledButton.icon(
              onPressed: () => _createSet(context, provider),
              icon: const Icon(Icons.add, size: 15),
              label: const Text('新建学期'),
            ),
          ],
        ),
        _PrefGroup(
          children: [
            for (final set in sets)
              _PrefRow(
                title: set.name,
                subtitle:
                    '${set.semesterStart.year}年${set.semesterStart.month}月${set.semesterStart.day}日开始 · 共 ${set.maxWeeks} 周',
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (set.id == provider.activeSetId)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Text(
                          '当前活跃',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: cs.primary,
                          ),
                        ),
                      )
                    else
                      OutlinedButton(
                        onPressed: () async {
                          await provider.switchSet(set.id);
                          if (context.mounted) {
                            AppToast.show(context, '已切换到「${set.name}」');
                          }
                        },
                        child: const Text('切换'),
                      ),
                    const SizedBox(width: 6),
                    IconButton(
                      tooltip: '编辑学期',
                      visualDensity: VisualDensity.compact,
                      iconSize: 16,
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: () => _renameSet(context, provider, set),
                    ),
                    if (sets.length > 1)
                      IconButton(
                        tooltip: '删除',
                        visualDensity: VisualDensity.compact,
                        iconSize: 16,
                        color: cs.error,
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () => _deleteSet(context, provider, set),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ],
    );
  }
}

// ── 5. 数据与备份 ────────────────────────────────────────

class _DataPane extends StatelessWidget {
  const _DataPane({this.onOpenAiAssistant});

  final VoidCallback? onOpenAiAssistant;

  Future<void> _exportJson(
    BuildContext context,
    ScheduleProvider provider,
  ) async {
    try {
      final rootOverlay = Overlay.maybeOf(context, rootOverlay: true);
      final jsonStr = await provider.exportJson();
      if (!context.mounted) return;
      final fileName =
          'schedule_backup_${DateFormat('yyyyMMdd_HHmmss').format(DateTime.now())}.json';
      final savedPath = await ScheduleBackupFileService.platform()
          .saveJsonWithPath(jsonContent: jsonStr, fileName: fileName);
      if (savedPath != null && context.mounted) {
        final savedLabel = UserFileSaveService.formatSavedPathLabel(
          savedPath,
          fallbackFileName: fileName,
        );
        AppToast.show(
          context,
          '已导出全量备份：$savedLabel',
          duration: const Duration(milliseconds: 4000),
          overlay: rootOverlay,
        );
      }
    } catch (e) {
      if (context.mounted) AppToast.show(context, '导出失败：$e', isError: true);
    }
  }

  Future<void> _importJson(
    BuildContext context,
    ScheduleProvider provider,
  ) async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
      );
      final path = result?.files.first.path;
      if (path == null || !context.mounted) return;
      final content = await File(path).readAsString();
      final envelope = ScheduleDataValidator.parseAnyBackupJson(content);
      if (!context.mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          if (envelope.isV3) {
            final v3 = envelope.v3!;
            return AlertDialog(
              title: const Text('确认覆盖导入全量备份 (v3.0)？'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '包含 ${v3.semesters.length} 个学期、${v3.subjects.length} 门课程、'
                    '${v3.scheduleSlots.length} 条排课、${v3.semesterTimeSlots.length} 条作息时间段。',
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '同时包含 ${v3.taskEvents.length} 条 DDL/考试、'
                    '${v3.courseNotes.length} 篇课程速记、'
                    '${v3.quizQuestions.length} 道题库题目与 '
                    '${v3.quizAttempts.length} 条作答记录。',
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '导入将覆盖当前工作台数据；写入前会自动在应用数据目录生成一份当前数据的安全恢复点。',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('确认导入'),
                ),
              ],
            );
          }
          final legacy = envelope.legacy!;
          return AlertDialog(
            title: Text('确认覆盖导入旧版备份 (v${legacy.version})？'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '检测到旧版仅课表备份：${legacy.courses.length} 条排课、'
                  '${legacy.isLegacy ? 1 : legacy.scheduleSets.length} 个课表集。',
                ),
                const SizedBox(height: 10),
                Text(
                  '注意：该旧版备份不包含 DDL、课程笔记与刷题题库，继续覆盖将清空这些学习资料（执行前会自动创建当前数据的 v3 安全恢复点）。',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(ctx).colorScheme.error,
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error,
                  foregroundColor: Theme.of(ctx).colorScheme.onError,
                ),
                child: const Text('确认覆盖导入'),
              ),
            ],
          );
        },
      );
      if (ok != true || !context.mounted) return;
      final workspace = context.tryRead<WorkspaceProvider>();
      final cloud = context.tryRead<CloudSyncProvider>();
      final res = await provider.importJson(content);
      await workspace?.refresh();
      await cloud?.refreshPendingDirtyCount();
      if (context.mounted) {
        final isV3 = res['isV3'] == true;
        AppToast.show(
          context,
          isV3
              ? '已恢复 ${res['semestersCount'] ?? 0} 学期、${res['subjectsCount'] ?? 0} 课程、'
                    '${res['tasksCount'] ?? 0} DDL、${res['notesCount'] ?? 0} 笔记、'
                    '${res['quizzesCount'] ?? 0} 题目'
              : '已导入 ${res['coursesCount'] ?? 0} 条排课、${res['setsCount'] ?? 0} 个学期',
        );
      }
    } on ScheduleDataValidationException catch (e) {
      if (context.mounted) {
        AppToast.show(context, '备份校验失败：${e.message}', isError: true);
      }
    } catch (e) {
      if (context.mounted) AppToast.show(context, '导入失败：$e', isError: true);
    }
  }

  Future<void> _clearCourses(
    BuildContext context,
    ScheduleProvider provider,
  ) async {
    final setName = provider.activeSet?.name ?? '当前学期';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空当前学期排课？'),
        content: Text('将删除「$setName」内的所有排课记录（不影响已归档的笔记与题库）。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            child: const Text('确认清空'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await provider.clearAllCourses();
      if (context.mounted) AppToast.show(context, '已清空「$setName」的排课');
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.read<ScheduleProvider>();
    final cs = Theme.of(context).colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _PaneHeader(
          title: '数据与备份',
          subtitle: '支持 WakeUp 原生 .bin 导入与标准 JSON 本地备份恢复。',
        ),
        _PrefGroup(
          title: '导入与迁移',
          children: [
            _PrefRow(
              title: '导入 WakeUp 课表 (.bin)',
              subtitle: '本地离线解析，自动创建独立新学期且不覆盖现有数据',
              trailing: FilledButton.tonalIcon(
                onPressed: () => WakeupBinImportHelper.importFromWakeupBin(
                  context,
                  provider,
                ),
                icon: const Icon(Icons.file_open_outlined, size: 15),
                label: const Text('选择文件'),
              ),
            ),
            _PrefRow(
              title: '导入 Excel / CSV 课表（离线）',
              subtitle: '零额度离线解析教务二维矩阵（含合并单元格）或清单式 .xlsx / .csv 课表',
              trailing: OutlinedButton.icon(
                onPressed: () => TabularScheduleImportHelper.importFromFile(
                  context,
                  provider,
                  workspaceProvider: context.tryRead<WorkspaceProvider>(),
                ),
                icon: const Icon(Icons.table_view_outlined, size: 15),
                label: const Text('选择表格'),
              ),
            ),
            if (onOpenAiAssistant != null)
              _PrefRow(
                title: '导入 Excel (.xlsx) / PDF / 课表截图',
                subtitle: '支持直接把教务处导出的表格、PDF 或截图拖入 AI 助手，确认后再批量落库',
                trailing: OutlinedButton.icon(
                  onPressed: onOpenAiAssistant,
                  icon: const Icon(Icons.auto_awesome_outlined, size: 15),
                  label: const Text('前往 AI 助手'),
                ),
              ),
            _PrefRow(
              title: '导出全量本地备份 (JSON v3.0)',
              subtitle: '导出全部学期、课程、作息、DDL/考试、笔记与刷题题库',
              trailing: OutlinedButton(
                onPressed: () => _exportJson(context, provider),
                child: const Text('导出 JSON'),
              ),
            ),
            _PrefRow(
              title: '导出系统日历 (.ics)',
              subtitle: '标准日历格式，支持课程与 DDL/考试一键导入 Apple / Google / Outlook 日历',
              trailing: OutlinedButton(
                onPressed: () {
                  IcsExportService.exportInteractive(
                    context,
                    schedule: provider,
                    workspace: context.tryRead<WorkspaceProvider>(),
                  );
                },
                child: const Text('导出 .ics'),
              ),
            ),
            _PrefRow(
              title: '导入系统日历 (.ics)',
              subtitle: '离线解析标准日历文件，追加导入课程排课与 DDL / 考试到当前学期',
              trailing: OutlinedButton(
                onPressed: () => IcsImportHelper.importFromIcs(
                  context,
                  provider,
                  workspaceProvider: context.tryRead<WorkspaceProvider>(),
                ),
                child: const Text('导入 .ics'),
              ),
            ),
            _PrefRow(
              title: '从 JSON 备份恢复',
              subtitle: '支持 v3.0 全量与旧版课表恢复（覆盖前自动保存本地安全恢复点）',
              trailing: OutlinedButton(
                onPressed: () => _importJson(context, provider),
                child: const Text('选择备份'),
              ),
            ),
            _PrefRow(
              title: '本地安全恢复点管理',
              subtitle: '查看最近 5 份自动保存的全量快照，支持手动新建与一键回滚',
              trailing: OutlinedButton.icon(
                onPressed: () => RestorePointsDialog.show(context),
                icon: const Icon(Icons.history_rounded, size: 15),
                label: const Text('管理恢复点'),
              ),
            ),
            _PrefRow(
              title: '载入全量体验演示数据',
              subtitle: '清空当前旧数据，生成 2026 秋季课表、DDL/考试、Markdown 速记与 26 道多题型题库',
              trailing: OutlinedButton(
                onPressed: () async {
                  final ok = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: const Text('替换为全量演示数据？'),
                      content: const Text(
                        '此操作将清空当前所有本地课表与记录，并载入全新演示工作台数据。'
                        '执行前若检测到现有学习数据，将自动保存一份本地安全恢复点以便随时回滚。',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: const Text('取消'),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: const Text('确认载入'),
                        ),
                      ],
                    ),
                  );
                  if (ok != true || !context.mounted) return;
                  final workspace = context.tryRead<WorkspaceProvider>();
                  final cloud = context.tryRead<CloudSyncProvider>();
                  final restorePointPath =
                      await provider.resetToDemoWorkspace();
                  await workspace?.refresh();
                  await cloud?.refreshPendingDirtyCount();
                  if (context.mounted) {
                    AppToast.show(
                      context,
                      restorePointPath != null
                          ? '已载入 2026 秋季全量体验数据（已自动保存原数据本地安全恢复点）'
                          : '已载入 2026 秋季全量体验数据',
                    );
                  }
                },
                child: const Text('一键载入'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        _PrefGroup(
          title: '危险操作',
          children: [
            _PrefRow(
              title: '清空当前学期排课',
              subtitle: '仅清除当前学期的周课表节次，保留其他学期与时间表',
              destructive: true,
              trailing: OutlinedButton(
                style: OutlinedButton.styleFrom(
                  foregroundColor: cs.error,
                  side: BorderSide(color: cs.error.withValues(alpha: 0.4)),
                ),
                onPressed: () => _clearCourses(context, provider),
                child: const Text('清空'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

// ── 6. AI 与云同步（双模统一 AI 引擎 + Supabase 账号双向增量同步） ──

class _AiAndSyncPane extends StatefulWidget {
  const _AiAndSyncPane();

  @override
  State<_AiAndSyncPane> createState() => _AiAndSyncPaneState();
}

class _AiAndSyncPaneState extends State<_AiAndSyncPane> {
  late final TextEditingController _urlCtrl;
  late final TextEditingController _keyCtrl;
  late final TextEditingController _modelCtrl;
  late final TextEditingController _supaUrlCtrl;
  late final TextEditingController _supaKeyCtrl;
  bool _obscureKey = true;
  bool _obscureSupaKey = true;
  bool _showServerConfig = false;
  bool _testingAi = false;

  @override
  void initState() {
    super.initState();
    final s = context.read<SettingsProvider>();
    _urlCtrl = TextEditingController(text: s.ocrApiUrl);
    _keyCtrl = TextEditingController(text: s.ocrApiKey);
    _modelCtrl = TextEditingController(text: s.ocrModelName);
    _supaUrlCtrl = TextEditingController(text: s.supabaseUrl);
    _supaKeyCtrl = TextEditingController(text: s.supabaseAnonKey);
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _keyCtrl.dispose();
    _modelCtrl.dispose();
    _supaUrlCtrl.dispose();
    _supaKeyCtrl.dispose();
    super.dispose();
  }

  Future<void> _saveAiConfig() async {
    final s = context.read<SettingsProvider>();
    // VER-APP-03：捕获安全凭证存储（DPAPI/Keystore）异常，防止保存自备 API Key 时崩溃
    try {
      await s.setOcrApiUrl(_urlCtrl.text.trim());
      await s.setOcrApiKey(_keyCtrl.text.trim());
      await s.setOcrModelName(_modelCtrl.text.trim());
      if (mounted) AppToast.show(context, 'AI 接口配置已保存');
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          UnifiedAiGateway.sanitizeUserErrorMessage(
            e,
            fallback: '保存 AI 配置失败，请检查系统凭证存储权限后重试',
          ),
          isError: true,
        );
      }
    }
  }

  Future<void> _saveServerConfig() async {
    final s = context.read<SettingsProvider>();
    await s.setCloudServerConfig(
      url: _supaUrlCtrl.text.trim(),
      anonKey: _supaKeyCtrl.text.trim(),
    );
    if (mounted) AppToast.show(context, '云端服务地址已保存');
  }

  Future<void> _resetToBuiltInServerConfig() async {
    final s = context.read<SettingsProvider>();
    await s.resetToBuiltInCloudServerConfig();
    if (!mounted) return;
    _supaUrlCtrl.text = s.supabaseUrl;
    _supaKeyCtrl.text = s.supabaseAnonKey;
    AppToast.show(context, '已恢复官方默认云服务地址');
  }

  Future<void> _testAiConnection() async {
    final s = context.read<SettingsProvider>();
    if (s.aiRouteMode == AiRouteMode.customApiKey) {
      try {
        await s.setOcrApiUrl(_urlCtrl.text.trim());
        await s.setOcrApiKey(_keyCtrl.text.trim());
        await s.setOcrModelName(_modelCtrl.text.trim());
      } catch (e) {
        if (mounted) {
          AppToast.show(
            context,
            UnifiedAiGateway.sanitizeUserErrorMessage(
              e,
              fallback: '保存 API Key 失败，无法测试连接',
            ),
            isError: true,
          );
        }
        return;
      }
    }
    if (!mounted) return;

    final cloud = context.tryRead<CloudSyncProvider>();

    final initialConfig = s.buildAiGatewayConfig(
      userAccessToken: cloud?.session?.accessToken,
    );
    if (!initialConfig.isReady &&
        initialConfig.routeMode == AiRouteMode.serverManaged &&
        s.hasCloudServerConfig &&
        !(cloud?.isLoggedIn ?? false)) {
      final loggedIn = await AccountAuthDialog.show(
        context,
        onOpenServerSettings: () => setState(() => _showServerConfig = true),
      );
      if (loggedIn != true || !mounted) return;
    }

    final config = s.buildAiGatewayConfig(
      userAccessToken: context.tryRead<CloudSyncProvider>()?.session?.accessToken,
    );
    setState(() => _testingAi = true);
    try {
      final reply = await UnifiedAiGateway(
        config: config,
        tokenProvider: cloud?.ensureValidAccessToken,
      ).ping();
      if (!mounted) return;
      AppToast.show(
        context,
        'AI 连接正常（回复：${reply.length > 20 ? '${reply.substring(0, 20)}…' : reply}）',
      );
    } catch (e) {
      if (!mounted) return;
      AppToast.show(
        context,
        '连接测试失败：${UnifiedAiGateway.sanitizeUserErrorMessage(e)}',
        isError: true,
      );
    } finally {
      if (mounted) setState(() => _testingAi = false);
    }
  }

  Future<void> _syncNow(CloudSyncProvider cloud) async {
    final schedule = context.read<ScheduleProvider>();
    final workspace = context.read<WorkspaceProvider>();
    try {
      final summary = await cloud.syncNow(
        onDataMerged: () {
          schedule.loadData();
          workspace.refresh();
        },
      );
      if (mounted) {
        AppToast.show(
          context,
          summary.conflictCount > 0
              ? '云同步完成（上传 ${summary.pushedCount} 条，拉取 ${summary.pulledCount} 条，发现 ${summary.conflictCount} 条冲突可查看）'
              : '云同步完成（上传 ${summary.pushedCount} 条，拉取 ${summary.pulledCount} 条）',
        );
      }
    } catch (e) {
      if (mounted) AppToast.show(context, '同步失败：$e', isError: true);
    }
  }

  Future<void> _confirmSignOut(CloudSyncProvider cloud) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出云端账号？'),
        content: const Text('退出后仅停止云端同步，当前设备上的课表、DDL、笔记与题库会全部保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认退出'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await cloud.signOut();
      if (mounted) AppToast.show(context, '已退出登录，当前为本地离线模式');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final settings = context.watch<SettingsProvider>();
    final cloud = context.tryWatch<CloudSyncProvider>();

    final loggedIn = cloud?.isLoggedIn ?? false;
    final isSyncing = cloud?.status == CloudSyncStatus.syncing;
    final isServerMode = settings.aiRouteMode == AiRouteMode.serverManaged;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _PaneHeader(
          title: 'AI 与云同步',
          subtitle: '管理账号双向增量云同步，以及驱动「课表识图」与「提纲出题」的统一 AI 引擎。',
        ),

        // ── 1. 账号与多端云同步 ──
        _PrefGroup(
          title: '账号与多端云同步',
          children: [
            if (loggedIn && cloud != null)
              _PrefRow(
                title: cloud.session!.email,
                subtitle: cloud.isSessionExpired
                    ? '登录凭证已过期，请重新登录以恢复多端同步'
                    : [
                        if (cloud.lastSyncedAt != null)
                          '上次同步：${DateFormat('M/d HH:mm').format(cloud.lastSyncedAt!)}'
                        else
                          '已登录云端账号',
                        if (cloud.pendingDirtyCount > 0)
                          '待同步 ${cloud.pendingDirtyCount} 条变更'
                        else
                          '本机与云端一致',
                      ].join(' · '),
                trailing: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    if (cloud.isSessionExpired)
                      FilledButton.icon(
                        onPressed: () => AccountAuthDialog.show(
                          context,
                          onOpenServerSettings: () =>
                              setState(() => _showServerConfig = true),
                        ),
                        icon: const Icon(Icons.login_rounded, size: 15),
                        label: const Text('重新登录'),
                      )
                    else
                      FilledButton.tonalIcon(
                        onPressed: isSyncing ? null : () => _syncNow(cloud),
                        icon: isSyncing
                            ? const SizedBox(
                                width: 13,
                                height: 13,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.sync_rounded, size: 15),
                        label: Text(isSyncing ? '同步中…' : '立即同步'),
                      ),
                    OutlinedButton(
                      onPressed: isSyncing
                          ? null
                          : () => _confirmSignOut(cloud),
                      child: const Text('退出'),
                    ),
                  ],
                ),
              )
            else
              _PrefRow(
                title: '本地离线模式',
                subtitle:
                    '所有数据默认保存在本地数据库；登录后自动合并离线数据并支持 Android / Windows 双向同步',
                trailing: FilledButton.icon(
                  onPressed: () => AccountAuthDialog.show(
                    context,
                    onOpenServerSettings: () =>
                        setState(() => _showServerConfig = true),
                  ),
                  icon: const Icon(Icons.login_rounded, size: 15),
                  label: const Text('登录 / 注册'),
                ),
              ),
            if (cloud != null && cloud.hasConflicts)
              _PrefRow(
                title: '发现 ${cloud.conflictCount} 条多端同步冲突',
                subtitle: '系统已优先收敛为较新的云端版本，可查看详情并选择改用本机版本重推',
                trailing: FilledButton.tonalIcon(
                  onPressed: () => SyncConflictsDialog.show(context),
                  icon: Icon(
                    Icons.compare_arrows_rounded,
                    size: 15,
                    color: ws.exam,
                  ),
                  label: const Text('查看处理'),
                ),
              ),
            if (cloud?.lastError != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Text(
                  '最近同步提示：${cloud!.lastError}',
                  style: TextStyle(fontSize: 12, color: ws.urgent),
                ),
              ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _PrefRow(
                  title: '云端服务地址',
                  subtitle: settings.hasCloudServerConfig
                      ? settings.supabaseUrl
                      : '未配置（本地离线完全可用；如需云同步或托管 AI，可填写自建 Supabase 地址）',
                  trailing: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      OutlinedButton.icon(
                        onPressed: () {
                          if (!settings.hasCloudServerConfig) {
                            setState(() => _showServerConfig = true);
                            AppToast.show(
                              context,
                              '请先填写并保存 Supabase 服务地址后再诊断连通性',
                              isError: true,
                            );
                            return;
                          }
                          ServerHealthDialog.show(
                            context,
                            supabaseUrl: settings.supabaseUrl,
                            supabaseAnonKey: settings.supabaseAnonKey,
                          );
                        },
                        icon: const Icon(
                          Icons.monitor_heart_outlined,
                          size: 15,
                        ),
                        label: const Text('一键诊断'),
                      ),
                      TextButton(
                        onPressed: () => setState(
                          () => _showServerConfig = !_showServerConfig,
                        ),
                        child: Text(_showServerConfig ? '收起' : '配置服务'),
                      ),
                    ],
                  ),
                ),
                if (_showServerConfig)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 2, 16, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        TextField(
                          controller: _supaUrlCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Supabase Project URL',
                            hintText: 'https://xxxx.supabase.co',
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _supaKeyCtrl,
                          obscureText: _obscureSupaKey,
                          decoration: InputDecoration(
                            labelText: 'Supabase Anon Key',
                            hintText: 'eyJhbGciOi...',
                            isDense: true,
                            suffixIcon: IconButton(
                              tooltip: _obscureSupaKey ? '显示密钥' : '隐藏密钥',
                              icon: Icon(
                                _obscureSupaKey
                                    ? Icons.visibility_outlined
                                    : Icons.visibility_off_outlined,
                                size: 18,
                              ),
                              onPressed: () => setState(
                                () => _obscureSupaKey = !_obscureSupaKey,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            if (settings.hasBuiltInCloudServerConfig &&
                                !settings.isUsingBuiltInCloudServerConfig)
                              OutlinedButton(
                                onPressed: _resetToBuiltInServerConfig,
                                child: const Text('恢复官方默认'),
                              ),
                            FilledButton.tonal(
                              onPressed: _saveServerConfig,
                              child: const Text('保存服务地址'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ),

        const SizedBox(height: 24),

        // ── 2. 统一 AI 引擎 ──
        Text(
          '统一 AI 引擎（课表识图 & 提纲出题）',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: ws.cardBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: ws.subtleBorder, width: 0.75),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '推理路由模式',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          isServerMode
                              ? '由云端服务安全代理调用 AI，无需在设备上保存个人密钥'
                              : '直连你自己的 DeepSeek / 百炼 / OpenAI 兼容接口（自备模型密钥）',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  SegmentedButton<AiRouteMode>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(
                        value: AiRouteMode.serverManaged,
                        label: Text('官方托管'),
                      ),
                      ButtonSegment(
                        value: AiRouteMode.customApiKey,
                        label: Text('自备 Key'),
                      ),
                    ],
                    selected: {settings.aiRouteMode},
                    onSelectionChanged: (v) => settings.setAiRouteMode(v.first),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              if (isServerMode)
                ValueListenableBuilder<AiQuotaInfo?>(
                  valueListenable: AiQuotaStore.instance.quota,
                  builder: (context, quotaInfo, _) {
                    final ready = loggedIn && settings.hasCloudServerConfig;
                    final quotaText = ready && quotaInfo != null
                        ? ' · 今日剩余 ${quotaInfo.remainingQuota}/${quotaInfo.dailyQuota} 次'
                        : '';
                    return Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: ws.sidebarBg.withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: ws.subtleBorder, width: 0.75),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            ready
                                ? Icons.verified_outlined
                                : Icons.lock_outline,
                            size: 18,
                            color: ready ? ws.done : cs.primary,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              ready
                                  ? '已就绪：使用当前云端账号安全验证（自动续期），享每日免费 AI 问答、识图与出题配额$quotaText。'
                                  : !settings.hasCloudServerConfig
                                  ? '需先在上方配置云端服务地址并登录账号，或切换至「自备 Key」直连 DeepSeek。'
                                  : '请先在上方登录账号以激活官方托管免费额度，或切换至「自备 Key」。',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                                height: 1.45,
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                )
              else ...[
                TextField(
                  controller: _urlCtrl,
                  decoration: const InputDecoration(
                    labelText: 'API Base URL',
                    hintText: 'https://api.deepseek.com/chat/completions',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _keyCtrl,
                  obscureText: _obscureKey,
                  decoration: InputDecoration(
                    labelText: 'API Key（自备模型密钥）',
                    hintText: 'sk-...',
                    isDense: true,
                    suffixIcon: IconButton(
                      tooltip: _obscureKey ? '显示密钥' : '隐藏密钥',
                      icon: Icon(
                        _obscureKey
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                        size: 18,
                      ),
                      onPressed: () =>
                          setState(() => _obscureKey = !_obscureKey),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _modelCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Model Name',
                    hintText: 'deepseek-chat',
                    isDense: true,
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '将自动补全接口路径；课表识图需选用支持视觉识图的模型。',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton.icon(
                    onPressed: _testingAi ? null : _testAiConnection,
                    icon: _testingAi
                        ? const SizedBox(
                            width: 13,
                            height: 13,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.network_check_outlined, size: 15),
                    label: Text(_testingAi ? '测试中…' : '测试连通性'),
                  ),
                  if (!isServerMode) ...[
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _saveAiConfig,
                      child: const Text('保存配置'),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 16),
              const Divider(height: 1),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'AI 数据外发与上下文精简',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '接收方：${settings.describeAiRecipient()} · '
                          '${settings.hasAiDataConsentFor(settings.aiRouteMode) ? '当前模式已授权' : '首次使用前确认'}',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  TextButton(
                    onPressed: (settings.aiConsentServerManaged ||
                            settings.aiConsentCustomApiKey)
                        ? () async {
                            await settings.resetAiDataConsents();
                            if (context.mounted) {
                              AppToast.show(context, '已重置 AI 数据外发授权');
                            }
                          }
                        : null,
                    child: const Text('重置授权'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text(
                  '分析时附带当前学期课表、待办 DDL 与错题本上下文',
                  style: TextStyle(fontSize: 12.5),
                ),
                subtitle: Text(
                  settings.aiShareWorkspaceContext
                      ? '开启后可自动对齐已有课程名与调课槽位；关闭后仅发送显式输入文本与附件'
                      : '已关闭：不向外部模型发送已有课表、待办与错题记录',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
                value: settings.aiShareWorkspaceContext,
                onChanged: settings.setAiShareWorkspaceContext,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ── 7. 关于 ──────────────────────────────────────────────

class _AboutPane extends StatelessWidget {
  const _AboutPane();

  // UI-16：复用单例 PackageInfo Future，避免每次 build() 重复查询，并对齐兜底版本号
  static final Future<PackageInfo> _packageInfoFuture =
      PackageInfo.fromPlatform();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _PaneHeader(
          title: '关于简课表',
          subtitle: '面向高校学生的 Android + Windows 个人学习工作台。',
        ),
        _PrefGroup(
          children: [
            _PrefRow(
              title: '应用版本',
              subtitle: '离线优先 · 本地数据库存储',
              trailing: FutureBuilder<PackageInfo>(
                future: _packageInfoFuture,
                builder: (context, snapshot) => Text(
                  'v${snapshot.data?.version ?? '3.4.0'}',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: cs.primary,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
              ),
            ),
            const _PrefRow(
              title: '架构理念',
              subtitle: '以「学期 → 课程空间」为轴，串联周课表、DDL 考试倒计时、Markdown 速记与错题刷题。',
              trailing: SizedBox.shrink(),
            ),
          ],
        ),
        const SizedBox(height: 20),
        _PrefGroup(
          title: 'Windows 键盘快捷键',
          children: [
            for (final item in const [
              ('全局命令面板（搜索课程 / DDL / 指令）', 'Ctrl + K'),
              ('切换 今日总览 / 周课表 / 课程空间', 'Ctrl + 1 / 2 / 3'),
              ('打开偏好设置', 'Ctrl + ,'),
              ('新建课程排课', 'Ctrl + N'),
              ('周课表上一周 / 下一周', 'Ctrl + [ / ]'),
              ('回到当前教学周', 'Ctrl + T'),
              ('展开或收起右侧检查器', 'Ctrl + B'),
              ('保存 Markdown 速记', 'Ctrl + S'),
              ('刷题选答 / 翻卡 / 下一题 / 返回', 'A–D · Space · Enter · Esc'),
            ])
              _PrefRow(
                title: item.$1,
                trailing: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: WorkspaceColors.of(context).sidebarBg,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(
                      color: WorkspaceColors.of(context).subtleBorder,
                      width: 0.75,
                    ),
                  ),
                  child: Text(
                    item.$2,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurfaceVariant,
                      fontFeatures: tabularFigureFeatures,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// 桌面级紧凑开关（38×22px，替代 52×32px 移动端巨型 Material Switch；完整支持键盘焦点、Enter/Space 切换、WCAG >= 3:1 焦点环与减弱动效）。
class _DesktopToggleSwitch extends StatefulWidget {
  const _DesktopToggleSwitch({
    required this.value,
    required this.onChanged,
    this.semanticLabel,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final String? semanticLabel;

  @override
  State<_DesktopToggleSwitch> createState() => _DesktopToggleSwitchState();
}

class _DesktopToggleSwitchState extends State<_DesktopToggleSwitch> {
  bool _focused = false;

  void _toggle() => widget.onChanged(!widget.value);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final animDuration = AppMotion.duration(
      context,
      const Duration(milliseconds: 140),
    );
    final thumbColor = widget.value
        ? cs.onPrimary
        : (isDark ? const Color(0xFFEAE7E0) : Colors.white);

    return Semantics(
      toggled: widget.value,
      enabled: true,
      label: widget.semanticLabel,
      onTap: _toggle,
      child: FocusableActionDetector(
        enabled: true,
        mouseCursor: SystemMouseCursors.click,
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _toggle();
              return null;
            },
          ),
        },
        onFocusChange: (focused) {
          if (_focused != focused) {
            setState(() => _focused = focused);
          }
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _toggle,
          child: AnimatedContainer(
            duration: animDuration,
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.full),
              border: Border.all(
                color: _focused ? cs.primary : Colors.transparent,
                width: 2,
              ),
            ),
            child: AnimatedContainer(
              duration: animDuration,
              curve: Curves.easeOutCubic,
              width: 38,
              height: 22,
              padding: const EdgeInsets.all(2.5),
              decoration: BoxDecoration(
                color: widget.value
                    ? cs.primary
                    : cs.onSurface.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(AppRadius.full),
                border: Border.all(
                  color: widget.value ? cs.primary : cs.outline,
                  width: 0.85,
                ),
              ),
              child: AnimatedAlign(
                duration: animDuration,
                curve: Curves.easeOutCubic,
                alignment: widget.value
                    ? Alignment.centerRight
                    : Alignment.centerLeft,
                child: Container(
                  width: 15.5,
                  height: 15.5,
                  decoration: BoxDecoration(
                    color: thumbColor,
                    shape: BoxShape.circle,
                    border: widget.value
                        ? null
                        : Border.all(color: ws.subtleBorder, width: 0.5),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

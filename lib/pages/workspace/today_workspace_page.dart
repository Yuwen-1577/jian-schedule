import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../models/course.dart';
import '../../models/time_slot.dart';
import '../../models/workspace/workspace_models.dart';
import '../../providers/cloud_sync_provider.dart';
import '../../providers/schedule_provider.dart';
import '../../providers/settings_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../utils/constants.dart';
import '../../utils/provider_extensions.dart';
import '../../utils/time_utils.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/desktop_command_palette.dart';
import '../../widgets/desktop_window_bar.dart';
import '../../widgets/motion_widgets.dart';
import '../../widgets/sync_conflicts_dialog.dart';
import '../course_detail_sheet.dart';
import '../settings_page.dart';
import 'account_auth_dialog.dart';
import 'note_editor_page.dart';
import 'quiz_session_page.dart';
import 'subject_space_view.dart';
import 'task_event_sheet.dart';

/// 今日工作台（桌面横屏与手机竖屏完全独立设计）：
/// - Windows 桌面 (`>= 840px`)：48px 顶栏内嵌 7 天快捷条 + 左右分隔线真双栏（左时间线日程 / 右键盘优先快速录 DDL）；
/// - Android 手机 (`< 840px`)：单手流式单栏，杜绝双重空状态。
class TodayWorkspacePage extends StatefulWidget {
  const TodayWorkspacePage({
    super.key,
    this.onOpenSubject,
    this.onOpenSchedule,
    this.onOpenAiAssistant,
    this.onOpenCommandPalette,
    this.onSelectTab,
    this.onOpenAiWithPrompt,
  });

  final ValueChanged<String>? onOpenSubject;
  final VoidCallback? onOpenSchedule;
  final VoidCallback? onOpenAiAssistant;
  final VoidCallback? onOpenCommandPalette;
  final ValueChanged<int>? onSelectTab;
  final ValueChanged<String>? onOpenAiWithPrompt;

  @override
  State<TodayWorkspacePage> createState() => _TodayWorkspacePageState();
}

class _TodayWorkspacePageState extends State<TodayWorkspacePage>
    with WidgetsBindingObserver {
  final TextEditingController _quickAddCtrl = TextEditingController();
  TaskEventKind _quickKind = TaskEventKind.ddl;
  bool _showCompleted = true;
  bool _submittingQuickTask = false;
  DateTime _now = DateTime.now();
  Timer? _clockTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 每 30 秒刷新正在上课进度条、倒计时与跨天状态
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!mounted) return;
      final next = DateTime.now();
      if (next.minute != _now.minute ||
          next.hour != _now.hour ||
          next.day != _now.day) {
        setState(() => _now = next);
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      setState(() => _now = DateTime.now());
    }
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _quickAddCtrl.dispose();
    super.dispose();
  }

  Future<void> _createTask(BuildContext context, {String? presetTitle}) async {
    final schedule = context.read<ScheduleProvider>();
    final ws = context.read<WorkspaceProvider>();
    final event = await TaskEventEditorSheet.show(
      context,
      semesterId: schedule.activeSetId,
      subjects: ws.subjects.map((s) => s.subject).toList(),
      existing: presetTitle != null && presetTitle.isNotEmpty
          ? TaskEvent(
              semesterId: schedule.activeSetId,
              kind: _quickKind,
              title: presetTitle,
              dueAt: DateTime.now().add(const Duration(days: 1)),
            )
          : null,
      onSave: ws.saveTaskEvent,
    );
    if (event != null && context.mounted) {
      AppToast.show(context, '已添加「${event.title}」');
    }
  }

  Future<void> _submitQuickTask(BuildContext context) async {
    if (_submittingQuickTask) return;
    final title = _quickAddCtrl.text.trim();
    if (title.isEmpty) return;
    final schedule = context.read<ScheduleProvider>();
    final ws = context.read<WorkspaceProvider>();
    final now = DateTime.now();
    final defaultDue = DateTime(
      now.year,
      now.month,
      now.day,
      23,
      59,
    ).add(const Duration(days: 1));
    setState(() => _submittingQuickTask = true);
    try {
      await ws.saveTaskEvent(
        TaskEvent(
          semesterId: schedule.activeSetId,
          kind: _quickKind,
          title: title,
          dueAt: defaultDue,
        ),
      );
      if (!mounted) return;
      _quickAddCtrl.clear();
      if (context.mounted) {
        AppToast.show(context, '已创建「$title」');
      }
    } catch (e) {
      if (context.mounted) {
        AppToast.show(context, '创建任务失败：$e', isError: true);
      }
    } finally {
      if (mounted) {
        setState(() => _submittingQuickTask = false);
      }
    }
  }

  Future<void> _editTask(BuildContext context, TaskEvent task) async {
    final schedule = context.read<ScheduleProvider>();
    final ws = context.read<WorkspaceProvider>();
    final updated = await TaskEventEditorSheet.show(
      context,
      semesterId: schedule.activeSetId,
      subjects: ws.subjects.map((s) => s.subject).toList(),
      existing: task,
      onSave: ws.saveTaskEvent,
    );
    if (updated != null && context.mounted) {
      AppToast.show(context, '已更新「${updated.title}」');
    }
  }

  Future<void> _toggleTask(BuildContext context, TaskEvent task) async {
    final ws = context.read<WorkspaceProvider>();
    await ws.toggleTaskDone(task);
    if (!context.mounted) return;
    AppToast.show(
      context,
      task.isDone ? '已恢复为待办' : '已完成「${task.title}」',
      actionLabel: '撤销',
      onAction: () => ws.toggleTaskDone(task.copyWith(isDone: !task.isDone)),
    );
  }

  void _openSubjectSpace(BuildContext context, String? subjectId) {
    if (subjectId == null) return;
    if (widget.onOpenSubject != null) {
      widget.onOpenSubject!(subjectId);
    } else {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => SubjectSpacePage(subjectId: subjectId),
        ),
      );
    }
  }

  Widget _buildWorkspaceErrorBanner(
    BuildContext context,
    WorkspaceProvider ws,
  ) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    return Semantics(
      liveRegion: true,
      container: true,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: Gap.md,
          vertical: Gap.sm,
        ),
        decoration: BoxDecoration(
          color: wsColors.urgentBg,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          border: Border.all(
            color: wsColors.urgent.withValues(alpha: 0.35),
            width: 0.75,
          ),
        ),
        child: Row(
          children: [
            Icon(Icons.error_outline, size: 18, color: wsColors.urgent),
            const SizedBox(width: Gap.sm),
            Expanded(
              child: Text(
                ws.loadError!,
                style: TextStyle(fontSize: 12.5, color: cs.onSurface),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: Gap.sm),
            TextButton.icon(
              onPressed: ws.loading ? null : ws.refresh,
              icon: const Icon(Icons.refresh, size: 15),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final schedule = context.watch<ScheduleProvider>();
    final ws = context.watch<WorkspaceProvider>();

    if (!schedule.initialized) {
      if (schedule.loadError != null) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.storage_outlined,
                  size: 36,
                  color: Theme.of(context).colorScheme.error,
                ),
                const SizedBox(height: 12),
                Text(
                  schedule.loadError!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 13),
                ),
                const SizedBox(height: 14),
                FilledButton.tonalIcon(
                  onPressed: schedule.loadData,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('重试加载本地数据'),
                ),
              ],
            ),
          ),
        );
      }
      return const Center(child: CircularProgressIndicator());
    }

    final now = _now;
    final today = DateTime(now.year, now.month, now.day);
    final selectedDate = schedule.selectedDate;
    final isToday = selectedDate == today;
    final teachingWeek = schedule.calculateTeachingWeekForDate(selectedDate);
    final dayCourses = schedule.getCoursesForDate(selectedDate);
    final todayCourses = schedule.getTodayCourses();
    final weekDay = '周${weekdayShortNames[selectedDate.weekday - 1]}';

    final desktop = isDesktopSize(MediaQuery.sizeOf(context));
    if (desktop) {
      return _buildDesktopToday(
        context,
        schedule: schedule,
        ws: ws,
        today: today,
        selectedDate: selectedDate,
        isToday: isToday,
        teachingWeek: teachingWeek,
        dayCourses: dayCourses,
        todayCourses: todayCourses,
        weekDay: weekDay,
      );
    }

    return _buildMobileToday(
      context,
      schedule: schedule,
      ws: ws,
      today: today,
      selectedDate: selectedDate,
      isToday: isToday,
      teachingWeek: teachingWeek,
      dayCourses: dayCourses,
      todayCourses: todayCourses,
      weekDay: weekDay,
    );
  }

  /// Windows 横屏专属今日工作台：顶部内嵌日期切换 + 真两栏分隔工作区（杜绝双重空状态卡片）。
  Widget _buildDesktopToday(
    BuildContext context, {
    required ScheduleProvider schedule,
    required WorkspaceProvider ws,
    required DateTime today,
    required DateTime selectedDate,
    required bool isToday,
    required int? teachingWeek,
    required List<Course> dayCourses,
    required List<Course> todayCourses,
    required String weekDay,
  }) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final monday = selectedDate.subtract(
      Duration(days: selectedDate.weekday - 1),
    );
    final pendingTasks = ws.tasks.where((t) => !t.isDone).toList();
    final doneTasks = ws.tasks.where((t) => t.isDone).toList();
    final subjectMap = {for (final s in ws.subjects) s.subject.id: s.subject};

    return LayoutBuilder(
      builder: (context, constraints) {
        final showFullWeekStrip = constraints.maxWidth >= 780;
        return Column(
          children: [
            // 统一 44px 融合式桌面顶栏（宽屏内联 7 日切换条，窄桌面自动收敛为上一天/今天/下一天避免溢出）
            DesktopHeaderBar(
              leading: [
                Text(
                  '${DateFormat('M月d日').format(selectedDate)} $weekDay',
                  style: AppTypography.displayStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.2,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
                const SizedBox(width: Gap.sm),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: cs.onSurface.withValues(alpha: 0.05),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    teachingWeek == null ? '假期 / 学期外' : '第 $teachingWeek 周',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: cs.onSurfaceVariant,
                      fontFeatures: tabularFigureFeatures,
                    ),
                  ),
                ),
              ],
              trailing: [
                IconButton(
                  tooltip: showFullWeekStrip ? '上一周' : '前一天',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.chevron_left),
                  onPressed: () => schedule.setSelectedDate(
                    selectedDate.subtract(
                      Duration(days: showFullWeekStrip ? 7 : 1),
                    ),
                  ),
                ),
                if (showFullWeekStrip)
                  for (int i = 0; i < 7; i++)
                    Builder(
                      builder: (context) {
                        final d = monday.add(Duration(days: i));
                        final sel = d == selectedDate;
                        final isT = d == today;
                        return Semantics(
                          button: true,
                          selected: sel,
                          label:
                              '${d.month}月${d.day}日，${weekdayNames[i]}${isT ? '，今天' : ''}',
                          child: ExcludeSemantics(
                            child: SpringTapScale(
                              pressedScale: 0.94,
                              child: InkWell(
                                borderRadius: BorderRadius.circular(6),
                                onTap: () => schedule.setSelectedDate(d),
                                child: AnimatedContainer(
                                  duration: AppMotion.duration(
                                    context,
                                    AppMotion.fastEffectsDuration,
                                  ),
                                  curve: AppMotion.fastEffectsCurve,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: sel
                                        ? cs.primary
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    '${weekdayShortNames[i]} ${d.day}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: sel || isT
                                          ? FontWeight.w600
                                          : FontWeight.w400,
                                      color: sel
                                          ? cs.onPrimary
                                          : (isT
                                                ? cs.primary
                                                : cs.onSurfaceVariant),
                                      fontFeatures: tabularFigureFeatures,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                IconButton(
                  tooltip: showFullWeekStrip ? '下一周' : '后一天',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.chevron_right),
                  onPressed: () => schedule.setSelectedDate(
                    selectedDate.add(Duration(days: showFullWeekStrip ? 7 : 1)),
                  ),
                ),
                const SizedBox(width: 4),
                OutlinedButton(
                  onPressed: isToday
                      ? null
                      : () => schedule.setSelectedDate(today),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(52, 26),
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                  ),
                  child: const Text('今天', style: TextStyle(fontSize: 11.5)),
                ),
              ],
            ),

        // 水平真两栏：左 54% 今日日程时间线 | 右 46% DDL 与考试工作台
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 左栏：今日课程时间线 + 今日复习聚焦
              Expanded(
                flex: 54,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(28, 22, 28, 32),
                  children: [
                    // 仅在今天确实有正在上或待上课程时，展示实时状态横幅（杜绝双重空状态）
                    if (isToday && todayCourses.isNotEmpty) ...[
                      _NowNextBanner(
                        courses: todayCourses,
                        timeSlots: schedule.timeSlots,
                        now: _now,
                        onOpenSubject: (id) => _openSubjectSpace(context, id),
                      ),
                      const SizedBox(height: 18),
                    ],
                    SizedBox(
                      height: 30,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Text(
                            isToday
                                ? '今日日程'
                                : '${DateFormat('M月d日').format(selectedDate)}日程',
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '${dayCourses.length} 节',
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                              fontFeatures: tabularFigureFeatures,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    if (dayCourses.isEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 24,
                          vertical: 34,
                        ),
                        decoration: BoxDecoration(
                          color: wsColors.cardBg,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: wsColors.subtleBorder,
                            width: 0.75,
                          ),
                        ),
                        child: Column(
                          children: [
                            Icon(
                              Icons.wb_sunny_outlined,
                              size: 28,
                              color: wsColors.done,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              isToday ? '今天没有排课安排' : '这一天没有排课安排',
                              style: const TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '适合整理课程速记、清一清右侧 DDL，或点下方复习聚焦刷几道错题。',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                              textAlign: TextAlign.center,
                            ),
                            if (widget.onOpenSchedule != null) ...[
                              const SizedBox(height: 14),
                              OutlinedButton.icon(
                                onPressed: widget.onOpenSchedule,
                                icon: const Icon(
                                  Icons.calendar_view_week_outlined,
                                  size: 15,
                                ),
                                label: const Text('查看整周课表'),
                              ),
                            ],
                          ],
                        ),
                      )
                    else
                      for (final c in dayCourses) ...[
                        _DesktopTimelineCourseRow(
                          course: c,
                          timeSlots: schedule.timeSlots,
                          onTap: () => CourseDetailBottomSheet.show(
                            context,
                            course: c,
                            onOpenSubject: widget.onOpenSubject,
                          ),
                          onOpenSubject: c.subjectId != null
                              ? () => _openSubjectSpace(context, c.subjectId)
                              : null,
                        ),
                        const SizedBox(height: 8),
                      ],
                    _DesktopStudyFocusSection(
                      ws: ws,
                      subjectMap: subjectMap,
                    ),
                  ],
                ),
              ),

              VerticalDivider(width: 1, color: wsColors.subtleBorder),

              // 右栏：键盘优先 DDL & 考试工作台
              Expanded(
                flex: 46,
                child: Container(
                  color: wsColors.sidebarBg.withValues(alpha: 0.35),
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(24, 22, 24, 32),
                    children: [
                      SizedBox(
                        height: 30,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            const Text(
                              'DDL 与考试倒计时',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '${pendingTasks.length} 待办',
                              style: TextStyle(
                                fontSize: 12,
                                color: pendingTasks.isNotEmpty
                                    ? wsColors.urgent
                                    : cs.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                            const Spacer(),
                            TextButton.icon(
                              onPressed: () => _createTask(context),
                              style: TextButton.styleFrom(
                                minimumSize: const Size(0, 28),
                                tapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                              ),
                              icon: const Icon(Icons.tune, size: 14),
                              label: const Text('完整新建'),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),

                      // 桌面键盘优先内联快速录入栏（输入标题直接回车即刻入库）
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: wsColors.cardBg,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: wsColors.subtleBorder,
                            width: 0.75,
                          ),
                        ),
                        child: Row(
                          children: [
                            Tooltip(
                              message: '点击切换任务类型（DDL / 考试）',
                              child: Semantics(
                                button: true,
                                label:
                                    '任务类型：${_quickKind == TaskEventKind.exam ? '考试' : '作业 DDL'}，点击切换',
                                child: ExcludeSemantics(
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(5),
                                    onTap: () => setState(() {
                                      _quickKind =
                                          _quickKind == TaskEventKind.ddl
                                          ? TaskEventKind.exam
                                          : TaskEventKind.ddl;
                                    }),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: _quickKind == TaskEventKind.exam
                                            ? wsColors.examBg
                                            : cs.primary.withValues(
                                                alpha: 0.1,
                                              ),
                                        borderRadius: BorderRadius.circular(5),
                                      ),
                                      child: Text(
                                        _quickKind == TaskEventKind.exam
                                            ? '考试'
                                            : 'DDL',
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                          color:
                                              _quickKind == TaskEventKind.exam
                                              ? wsColors.exam
                                              : cs.primary,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Semantics(
                                label: '快速添加任务标题',
                                child: TextField(
                                  controller: _quickAddCtrl,
                                  style: const TextStyle(fontSize: 13),
                                  decoration: const InputDecoration(
                                    hintText: '快速记一条任务（默认明晚截止），回车保存…',
                                    hintStyle: TextStyle(fontSize: 12.5),
                                    border: InputBorder.none,
                                    enabledBorder: InputBorder.none,
                                    focusedBorder: InputBorder.none,
                                    filled: false,
                                    isDense: true,
                                    contentPadding: EdgeInsets.symmetric(
                                      vertical: 8,
                                    ),
                                  ),
                                  onSubmitted: (_) => _submitQuickTask(context),
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: _submittingQuickTask ? '保存中…' : '回车添加',
                              visualDensity: VisualDensity.compact,
                              iconSize: 17,
                              color: cs.primary,
                              icon: _submittingQuickTask
                                  ? const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.keyboard_return),
                              onPressed: _submittingQuickTask
                                  ? null
                                  : () => _submitQuickTask(context),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),

                      if (ws.loadError != null) ...[
                        _buildWorkspaceErrorBanner(context, ws),
                        const SizedBox(height: 12),
                      ],

                      if (pendingTasks.isEmpty && doneTasks.isEmpty)
                        if (ws.loadError != null)
                          const SizedBox.shrink()
                        else if (ws.loading)
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 28),
                            child: Center(child: CircularProgressIndicator()),
                          )
                        else
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 28),
                            child: Center(
                              child: Text(
                                '当前没有待办 DDL 或考试安排',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                          )
                      else ...[
                        for (final task in pendingTasks) ...[
                          TaskEventRowCard(
                            event: task,
                            subjectName: subjectMap[task.subjectId]?.name,
                            subjectColor: subjectMap[task.subjectId] != null
                                ? intToColor(
                                    subjectMap[task.subjectId]!.colorValue,
                                  )
                                : null,
                            onToggleDone: () => _toggleTask(context, task),
                            onTap: () => _editTask(context, task),
                            onDelete: () =>
                                deleteTaskEventWithUndo(context, ws, task),
                          ),
                          const SizedBox(height: 8),
                        ],
                        if (doneTasks.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Semantics(
                            button: true,
                            toggled: _showCompleted,
                            label:
                                '${_showCompleted ? '收起' : '展开'}已完成任务，共 ${doneTasks.length} 项',
                            child: ExcludeSemantics(
                              child: InkWell(
                                borderRadius: BorderRadius.circular(5),
                                onTap: () => setState(
                                  () => _showCompleted = !_showCompleted,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 4,
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        _showCompleted
                                            ? Icons.keyboard_arrow_down
                                            : Icons.keyboard_arrow_right,
                                        size: 16,
                                        color: cs.onSurfaceVariant,
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        '已完成 (${doneTasks.length})',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w500,
                                          color: cs.onSurfaceVariant,
                                          fontFeatures: tabularFigureFeatures,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                          if (_showCompleted) ...[
                            const SizedBox(height: 6),
                            for (final task in doneTasks.take(10)) ...[
                              TaskEventRowCard(
                                event: task,
                                subjectName: subjectMap[task.subjectId]?.name,
                                subjectColor: subjectMap[task.subjectId] != null
                                    ? intToColor(
                                        subjectMap[task.subjectId]!.colorValue,
                                      )
                                    : null,
                                onToggleDone: () => _toggleTask(context, task),
                                onTap: () => _editTask(context, task),
                                onDelete: () =>
                                deleteTaskEventWithUndo(context, ws, task),
                              ),
                              const SizedBox(height: 6),
                            ],
                          ],
                        ],
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
      },
    );
  }

  /// Android 手机竖屏流式单栏。
  Widget _buildMobileToday(
    BuildContext context, {
    required ScheduleProvider schedule,
    required WorkspaceProvider ws,
    required DateTime today,
    required DateTime selectedDate,
    required bool isToday,
    required int? teachingWeek,
    required List<Course> dayCourses,
    required List<Course> todayCourses,
    required String weekDay,
  }) {
    final cs = Theme.of(context).colorScheme;

    return SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.md, Gap.lg, Gap.md),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${DateFormat('M月d日').format(selectedDate)} $weekDay',
                        style: AppTypography.displayStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.3,
                          fontFeatures: tabularFigureFeatures,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${schedule.activeSet?.name ?? '当前学期'} · '
                        '${teachingWeek == null ? '假期 / 学期外' : '第 $teachingWeek 周'}',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (!isToday)
                  TextButton(
                    onPressed: () => schedule.setSelectedDate(today),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    child: const Text('今天', style: TextStyle(fontSize: 13)),
                  ),
                IconButton(
                  tooltip: '全局搜索',
                  icon: const Icon(Icons.search_rounded),
                  onPressed: () {
                    // UI-01：优先复用 HomePage 的跨端命令面板回调，保证移动端全 Tab 与 AI 提问均生效
                    if (widget.onOpenCommandPalette != null) {
                      widget.onOpenCommandPalette!();
                      return;
                    }
                    DesktopCommandPalette.show(
                      context,
                      onSelectTab: (idx) {
                        if (widget.onSelectTab != null) {
                          widget.onSelectTab!(idx);
                        } else if (idx == 1) {
                          widget.onOpenSchedule?.call();
                        } else if (idx == 3) {
                          widget.onOpenAiAssistant?.call();
                        }
                      },
                      onSelectSubject: (id) => _openSubjectSpace(context, id),
                      onOpenSettingsTab: (tab) => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => SettingsPage(initialTab: tab),
                        ),
                      ),
                      onOpenAiAssistant: (prompt) {
                        if (widget.onOpenAiWithPrompt != null) {
                          widget.onOpenAiWithPrompt!(prompt);
                        } else {
                          widget.onOpenAiAssistant?.call();
                        }
                      },
                    );
                  },
                ),
                FilledButton.tonalIcon(
                  onPressed: () => _createTask(context),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  icon: const Icon(Icons.add_task_outlined, size: 17),
                  label: const Text('记 DDL', style: TextStyle(fontSize: 12.5)),
                ),
                IconButton(
                  tooltip: '设置',
                  icon: const Icon(Icons.settings_outlined),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const SettingsPage()),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(Gap.lg, 0, Gap.lg, Gap.xl),
              children: [
                if (isToday && todayCourses.isNotEmpty) ...[
                  _NowNextBanner(
                    courses: todayCourses,
                    timeSlots: schedule.timeSlots,
                    now: _now,
                    onOpenSubject: (id) => _openSubjectSpace(context, id),
                  ),
                  const SizedBox(height: Gap.md),
                ],
                _WeekDateStrip(
                  selectedDate: selectedDate,
                  today: today,
                  onSelect: schedule.setSelectedDate,
                ),
                const SizedBox(height: Gap.md),
                _MobileCloudSyncStrip(
                  onDataMerged: () {
                    schedule.loadData();
                    ws.refresh();
                  },
                ),
                const SizedBox(height: Gap.lg),
                _DayScheduleList(
                  courses: dayCourses,
                  timeSlots: schedule.timeSlots,
                  isToday: isToday,
                  onTapCourse: (c) => CourseDetailBottomSheet.show(
                    context,
                    course: c,
                    onOpenSubject: widget.onOpenSubject,
                  ),
                ),
                const SizedBox(height: Gap.xl),
                if (ws.loadError != null) ...[
                  _buildWorkspaceErrorBanner(context, ws),
                  const SizedBox(height: Gap.md),
                ],
                _UpcomingTasksPanel(
                  tasks: ws.tasks,
                  subjects: ws.subjects,
                  loading: ws.loading,
                  hasError: ws.loadError != null,
                  onToggle: (t) => _toggleTask(context, t),
                  onEdit: (t) => _editTask(context, t),
                  onDelete: (t) => deleteTaskEventWithUndo(context, ws, t),
                  onCreate: () => _createTask(context),
                ),
                if (ws.subjects.any((s) => s.wrongQuizCount > 0)) ...[
                  const SizedBox(height: Gap.xl),
                  _MobileWrongQuizFocusCard(
                    subjects: ws.subjects
                        .where((s) => s.wrongQuizCount > 0)
                        .toList(),
                    onReviewSubject: (summary) async {
                      await Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => QuizSessionPage(
                            subjectId: summary.subject.id,
                            subjectName: summary.subject.name,
                            wrongOnly: true,
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MobileCloudSyncStrip extends StatefulWidget {
  const _MobileCloudSyncStrip({required this.onDataMerged});

  final VoidCallback onDataMerged;

  @override
  State<_MobileCloudSyncStrip> createState() => _MobileCloudSyncStripState();
}

class _MobileCloudSyncStripState extends State<_MobileCloudSyncStrip> {
  bool _syncing = false;

  @override
  Widget build(BuildContext context) {
    final cloud = context.tryWatch<CloudSyncProvider>();
    final settings = context.tryWatch<SettingsProvider>();
    if (cloud == null) return const SizedBox.shrink();
    if (!cloud.isServerConfigured && !(settings?.hasCloudServerConfig ?? false)) {
      return const SizedBox.shrink();
    }

    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final isLoggedIn = cloud.isLoggedIn;
    final isBusy = _syncing || cloud.status == CloudSyncStatus.syncing;

    final Color dotColor;
    final String label;
    final String actionLabel;

    if (!isLoggedIn) {
      dotColor = cs.primary;
      label = '本地离线模式 · 登录开启双端云同步与免费 AI';
      actionLabel = '登录';
    } else if (cloud.isSessionExpired) {
      dotColor = ws.urgent;
      label = '云端登录已过期，请重新登录';
      actionLabel = '重登';
    } else if (cloud.hasConflicts) {
      dotColor = ws.exam;
      label = '发现 ${cloud.conflictCount} 条同步冲突待查看';
      actionLabel = '处理';
    } else if (cloud.status == CloudSyncStatus.error) {
      dotColor = ws.urgent;
      label = '云同步异常，点击立即重试';
      actionLabel = '重试';
    } else if (isBusy) {
      dotColor = cs.primary;
      label = '正在双向同步课表与学习数据…';
      actionLabel = '同步中';
    } else if (cloud.pendingDirtyCount > 0) {
      dotColor = ws.exam;
      label = '有 ${cloud.pendingDirtyCount} 项本地变更待同步';
      actionLabel = '同步';
    } else {
      dotColor = ws.done;
      final timeLabel = cloud.lastSyncedAt == null
          ? '已连接云同步'
          : '已同步 · ${DateFormat('HH:mm').format(cloud.lastSyncedAt!)}';
      label = timeLabel;
      actionLabel = '同步';
    }

    Future<void> handleAction() async {
      if (!isLoggedIn || cloud.isSessionExpired) {
        await AccountAuthDialog.show(context);
        return;
      }
      if (cloud.hasConflicts) {
        await SyncConflictsDialog.show(context);
        return;
      }
      if (isBusy) return;
      setState(() => _syncing = true);
      try {
        final summary = await cloud.syncNow(onDataMerged: widget.onDataMerged);
        if (context.mounted) {
          AppToast.show(
            context,
            '云同步完成（上传 ${summary.pushedCount} 条，拉取 ${summary.pulledCount} 条）',
          );
        }
      } catch (e) {
        if (context.mounted) {
          AppToast.show(context, '同步失败：$e', isError: true);
        }
      } finally {
        if (mounted) setState(() => _syncing = false);
      }
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: ws.cardBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: ws.subtleBorder, width: 0.75),
      ),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ),
          const SizedBox(width: 6),
          TextButton(
            onPressed: isBusy ? null : handleAction,
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: const Size(44, 34),
            ),
            child: Text(
              actionLabel,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

class _MobileWrongQuizFocusCard extends StatelessWidget {
  const _MobileWrongQuizFocusCard({
    required this.subjects,
    required this.onReviewSubject,
  });

  final List<SubjectSummary> subjects;
  final Future<void> Function(SubjectSummary summary) onReviewSubject;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final totalWrong = subjects.fold<int>(0, (sum, s) => sum + s.wrongQuizCount);
    final top = subjects.reduce(
      (a, b) => a.wrongQuizCount >= b.wrongQuizCount ? a : b,
    );

    return Container(
      padding: const EdgeInsets.all(Gap.md),
      decoration: BoxDecoration(
        color: ws.cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: ws.subtleBorder, width: 0.75),
      ),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: ws.urgentBg,
              borderRadius: BorderRadius.circular(9),
            ),
            child: Icon(Icons.replay_rounded, size: 18, color: ws.urgent),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '待复刷错题 · 共 $totalWrong 道',
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '「${top.subject.name}」有 ${top.wrongQuizCount} 道错题可立即巩固',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.tonal(
            onPressed: () => onReviewSubject(top),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 12),
            ),
            child: const Text('去复刷', style: TextStyle(fontSize: 12.5)),
          ),
        ],
      ),
    );
  }
}

class _DesktopTimelineCourseRow extends StatelessWidget {
  const _DesktopTimelineCourseRow({
    required this.course,
    required this.timeSlots,
    required this.onTap,
    this.onOpenSubject,
  });

  final Course course;
  final List<TimeSlot> timeSlots;
  final VoidCallback onTap;
  final VoidCallback? onOpenSubject;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = ensureAccessibleAccent(
      intToColor(course.colorValue),
      ws.cardBg,
      isDark: isDark,
      minContrast: 3.5,
    );
    final slotsByPeriod = {for (final s in timeSlots) s.period: s};
    final start = slotsByPeriod[course.startPeriod]?.startTime ?? '--:--';
    final end = slotsByPeriod[course.endPeriod]?.endTime ?? '--:--';

    return Material(
      color: ws.cardBg,
      borderRadius: BorderRadius.circular(9),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(9),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: ws.subtleBorder, width: 0.75),
          ),
          child: Row(
            children: [
              SizedBox(
                width: 52,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      start,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        fontFeatures: tabularFigureFeatures,
                      ),
                    ),
                    Text(
                      end,
                      style: TextStyle(
                        fontSize: 11,
                        color: cs.onSurfaceVariant,
                        fontFeatures: tabularFigureFeatures,
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                width: 3.5,
                height: 34,
                margin: const EdgeInsets.only(right: 12),
                decoration: BoxDecoration(
                  color: accent,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      course.name,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [
                        '第 ${course.startPeriod}–${course.endPeriod} 节',
                        if (course.room.isNotEmpty) course.room,
                        if (course.teacher.isNotEmpty) course.teacher,
                      ].join(' · '),
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                        fontFeatures: tabularFigureFeatures,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              if (onOpenSubject != null)
                TextButton(
                  onPressed: onOpenSubject,
                  child: const Text('课程空间 →', style: TextStyle(fontSize: 12)),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 顶部实时状态横幅：精准区分「正在上课（含进度）」「下一节课（含倒计时）」。
class _NowNextBanner extends StatelessWidget {
  const _NowNextBanner({
    required this.courses,
    required this.timeSlots,
    required this.now,
    required this.onOpenSubject,
  });

  final List<Course> courses;
  final List<TimeSlot> timeSlots;
  final DateTime now;
  final ValueChanged<String?> onOpenSubject;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final nowMin = now.hour * 60 + now.minute;

    Course? ongoing;
    double ongoingProgress = 0;
    int remainingMin = 0;
    Course? upcoming;
    int untilStartMin = 0;

    for (final c in courses) {
      final startSlot = _slotForPeriod(c.startPeriod);
      final endSlot = _slotForPeriod(c.endPeriod);
      if (startSlot == null || endSlot == null) continue;
      final startMin = TimeUtils.parseMinutes(startSlot.startTime);
      final endMin = TimeUtils.parseMinutes(endSlot.endTime);
      if (endMin <= startMin) continue;

      if (nowMin >= startMin && nowMin < endMin) {
        ongoing = c;
        ongoingProgress = (nowMin - startMin) / (endMin - startMin);
        remainingMin = endMin - nowMin;
        break;
      }
      if (nowMin < startMin && upcoming == null) {
        upcoming = c;
        untilStartMin = startMin - nowMin;
      }
    }

    final active = ongoing ?? upcoming;
    if (active == null) {
      return const SizedBox.shrink();
    }

    final isOngoing = ongoing != null;
    final rawAccent = intToColor(active.colorValue);
    final badgeBg = Color.alphaBlend(
      (isOngoing ? rawAccent : cs.primary).withValues(alpha: 0.14),
      ws.cardBg,
    );
    final accent = ensureAccessibleAccent(
      rawAccent,
      badgeBg,
      isDark: isDark,
      minContrast: 4.5,
    );
    final badgeText = isOngoing
        ? '正在上课 · 还剩 $remainingMin 分钟'
        : untilStartMin < 60
        ? '下一节 · $untilStartMin 分钟后'
        : '下一节 · ${untilStartMin ~/ 60} 小时 ${untilStartMin % 60} 分后';

    return Semantics(
      button: active.subjectId != null,
      child: Material(
        color: ws.cardBg,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: active.subjectId != null
            ? () => onOpenSubject(active.subjectId)
            : null,
        child: Container(
          padding: const EdgeInsets.all(Gap.md),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: isOngoing
                  ? accent.withValues(alpha: 0.55)
                  : ws.subtleBorder,
              width: isOngoing ? 1.1 : 0.75,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      badgeText,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: isOngoing ? accent : cs.primary,
                        fontFeatures: tabularFigureFeatures,
                      ),
                    ),
                  ),
                  const Spacer(),
                  if (active.subjectId != null)
                    Text(
                      '课程空间 →',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                active.name,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.2,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                [
                  '第 ${active.startPeriod}–${active.endPeriod} 节',
                  if (active.room.isNotEmpty) active.room,
                  if (active.teacher.isNotEmpty) active.teacher,
                ].join(' · '),
                style: TextStyle(
                  fontSize: 12.5,
                  color: cs.onSurfaceVariant,
                  fontFeatures: tabularFigureFeatures,
                ),
              ),
              if (isOngoing) ...[
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.full),
                  child: LinearProgressIndicator(
                    value: ongoingProgress.clamp(0.0, 1.0),
                    minHeight: 4,
                    color: accent,
                    backgroundColor: accent.withValues(alpha: 0.14),
                    semanticsLabel: '${active.name}上课进度',
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      ),
    );
  }

  TimeSlot? _slotForPeriod(int period) {
    for (final s in timeSlots) {
      if (s.period == period) return s;
    }
    return null;
  }
}

class _WeekDateStrip extends StatelessWidget {
  const _WeekDateStrip({
    required this.selectedDate,
    required this.today,
    required this.onSelect,
  });

  final DateTime selectedDate;
  final DateTime today;
  final ValueChanged<DateTime> onSelect;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final monday = selectedDate.subtract(
      Duration(days: selectedDate.weekday - 1),
    );

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: Gap.xs, vertical: Gap.sm),
      decoration: BoxDecoration(
        color: ws.cardBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: ws.subtleBorder, width: 0.75),
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: '上一周',
            icon: const Icon(Icons.chevron_left, size: 20),
            onPressed: () =>
                onSelect(selectedDate.subtract(const Duration(days: 7))),
          ),
          for (int i = 0; i < 7; i++)
            Expanded(
              child: Builder(
                builder: (context) {
                  final date = monday.add(Duration(days: i));
                  final selected = date == selectedDate;
                  final isToday = date == today;
                  return Semantics(
                    button: true,
                    selected: selected,
                    label:
                        '${date.month}月${date.day}日，${weekdayNames[i]}${isToday ? '，今天' : ''}',
                    child: ExcludeSemantics(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        onTap: () => onSelect(date),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 48),
                          child: Container(
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            decoration: BoxDecoration(
                              color: selected ? cs.primary : Colors.transparent,
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                            ),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  weekdayShortNames[i],
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: selected
                                        ? cs.onPrimary
                                        : cs.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  '${date.day}',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: selected || isToday
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: selected
                                        ? cs.onPrimary
                                        : (isToday ? cs.primary : cs.onSurface),
                                    fontFeatures: tabularFigureFeatures,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          IconButton(
            tooltip: '下一周',
            icon: const Icon(Icons.chevron_right, size: 20),
            onPressed: () => onSelect(selectedDate.add(const Duration(days: 7))),
          ),
        ],
      ),
    );
  }
}

class _DayScheduleList extends StatelessWidget {
  const _DayScheduleList({
    required this.courses,
    required this.timeSlots,
    required this.isToday,
    required this.onTapCourse,
  });

  final List<Course> courses;
  final List<TimeSlot> timeSlots;
  final bool isToday;
  final ValueChanged<Course> onTapCourse;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          isToday ? '今日课程 (${courses.length})' : '当日课程 (${courses.length})',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
            fontFeatures: tabularFigureFeatures,
          ),
        ),
        const SizedBox(height: Gap.sm),
        if (courses.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(Gap.xl),
              child: Center(
                child: Text(
                  isToday ? '今天没有排课，适合整理速记或清一清 DDL' : '这一天没有排课',
                  style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13.5),
                ),
              ),
            ),
          )
        else
          for (final c in courses) ...[
            Material(
              color: ws.cardBg,
              borderRadius: BorderRadius.circular(10),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => onTapCourse(c),
                child: Container(
                  padding: const EdgeInsets.all(Gap.md),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: ws.subtleBorder, width: 0.75),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 3.5,
                        height: 40,
                        decoration: BoxDecoration(
                          color: intToColor(c.colorValue),
                          borderRadius: BorderRadius.circular(AppRadius.full),
                        ),
                      ),
                      const SizedBox(width: Gap.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              c.name,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              [
                                _formatSlotRange(c),
                                if (c.room.isNotEmpty) c.room,
                                if (c.teacher.isNotEmpty) c.teacher,
                              ].join(' · '),
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        Icons.chevron_right,
                        size: 18,
                        color: cs.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: Gap.sm),
          ],
      ],
    );
  }

  String _formatSlotRange(Course c) {
    final slotsByPeriod = {for (final s in timeSlots) s.period: s};
    final start = slotsByPeriod[c.startPeriod]?.startTime;
    final end = slotsByPeriod[c.endPeriod]?.endTime;
    if (start != null && end != null) {
      return '$start–$end (第${c.startPeriod}–${c.endPeriod}节)';
    }
    return '第${c.startPeriod}–${c.endPeriod}节';
  }
}

class _UpcomingTasksPanel extends StatelessWidget {
  const _UpcomingTasksPanel({
    required this.tasks,
    required this.subjects,
    this.loading = false,
    this.hasError = false,
    required this.onToggle,
    required this.onEdit,
    required this.onDelete,
    required this.onCreate,
  });

  final List<TaskEvent> tasks;
  final List<SubjectSummary> subjects;
  final bool loading;
  final bool hasError;
  final ValueChanged<TaskEvent> onToggle;
  final ValueChanged<TaskEvent> onEdit;
  final ValueChanged<TaskEvent> onDelete;
  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final subjectMap = {for (final s in subjects) s.subject.id: s.subject};
    final pending = tasks.where((t) => !t.isDone).toList();
    final done = tasks.where((t) => t.isDone).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'DDL 与考试倒计时 (${pending.length} 待办)',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurfaceVariant,
                  fontFeatures: tabularFigureFeatures,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            TextButton.icon(
              onPressed: onCreate,
              icon: const Icon(Icons.add, size: 16),
              label: const Text('新增'),
            ),
          ],
        ),
        const SizedBox(height: Gap.xs),
        if (tasks.isEmpty)
          if (hasError)
            const SizedBox.shrink()
          else if (loading)
            const Padding(
              padding: EdgeInsets.all(Gap.xl),
              child: Center(child: CircularProgressIndicator()),
            )
          else
            Card(
              child: Padding(
                padding: const EdgeInsets.all(Gap.xl),
                child: Column(
                  children: [
                    Icon(
                      Icons.task_alt_outlined,
                      size: 32,
                      color: cs.onSurfaceVariant.withValues(alpha: 0.55),
                    ),
                    const SizedBox(height: Gap.sm),
                    const Text(
                      '近期没有 DDL 或考试倒计时',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '记下实验报告、论文截稿与期中期末考试，系统会按紧急程度自动排序。',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            )
        else ...[
          for (final task in pending) ...[
            TaskEventRowCard(
              event: task,
              subjectName: subjectMap[task.subjectId]?.name,
              subjectColor: subjectMap[task.subjectId] != null
                  ? intToColor(subjectMap[task.subjectId]!.colorValue)
                  : null,
              onToggleDone: () => onToggle(task),
              onTap: () => onEdit(task),
              onDelete: () => onDelete(task),
            ),
            const SizedBox(height: Gap.sm),
          ],
          if (done.isNotEmpty) ...[
            const SizedBox(height: Gap.md),
            Text(
              '已完成 (${done.length})',
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurfaceVariant,
                fontFeatures: tabularFigureFeatures,
              ),
            ),
            const SizedBox(height: Gap.xs),
            for (final task in done.take(8)) ...[
              TaskEventRowCard(
                event: task,
                subjectName: subjectMap[task.subjectId]?.name,
                subjectColor: subjectMap[task.subjectId] != null
                    ? intToColor(subjectMap[task.subjectId]!.colorValue)
                    : null,
                onToggleDone: () => onToggle(task),
                onTap: () => onEdit(task),
                onDelete: () => onDelete(task),
              ),
              const SizedBox(height: Gap.sm),
            ],
          ],
        ],
      ],
    );
  }
}

/// 桌面今日总览左栏下方「今日复习聚焦」：错题一键开刷 + 置顶/近期速记直达，消除少课日大片留白。
class _DesktopStudyFocusSection extends StatelessWidget {
  const _DesktopStudyFocusSection({required this.ws, required this.subjectMap});

  final WorkspaceProvider ws;
  final Map<String, Subject> subjectMap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final wrongSubjects = ws.subjects
        .where((s) => s.wrongQuizCount > 0)
        .take(3)
        .toList();
    final recentNotes = ws.semesterNotes.take(3).toList();

    if (wrongSubjects.isEmpty && recentNotes.isEmpty) {
      return const SizedBox.shrink();
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 22),
        SizedBox(
          height: 28,
          child: Row(
            children: [
              const Text(
                '今日复习聚焦',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 8),
              Text(
                '错题攻坚与近期速记',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        if (wrongSubjects.isNotEmpty) ...[
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: wsColors.cardBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: wsColors.subtleBorder, width: 0.75),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '待攻克错题',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 8),
                for (int i = 0; i < wrongSubjects.length; i++) ...[
                  if (i > 0) Divider(color: wsColors.subtleBorder, height: 14),
                  Builder(
                    builder: (context) {
                      final s = wrongSubjects[i];
                      return Row(
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: intToColor(s.subject.colorValue),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              s.subject.name,
                              style: const TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: wsColors.urgentBg,
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              '${s.wrongQuizCount} 道错题',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: wsColors.urgent,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          TextButton(
                            onPressed: () => Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => QuizSessionPage(
                                  subjectId: s.subject.id,
                                  subjectName: s.subject.name,
                                  wrongOnly: true,
                                ),
                              ),
                            ),
                            style: TextButton.styleFrom(
                              minimumSize: const Size(0, 28),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: const Text(
                              '去刷错题 →',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ],
              ],
            ),
          ),
          if (recentNotes.isNotEmpty) const SizedBox(height: 10),
        ],
        if (recentNotes.isNotEmpty)
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: wsColors.cardBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: wsColors.subtleBorder, width: 0.75),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '置顶与近期速记',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 8),
                for (int i = 0; i < recentNotes.length; i++) ...[
                  if (i > 0) const SizedBox(height: 4),
                  Builder(
                    builder: (context) {
                      final note = recentNotes[i];
                      final subject = subjectMap[note.subjectId];
                      return InkWell(
                        borderRadius: BorderRadius.circular(7),
                        onTap: () async {
                          await Navigator.of(context).push<CourseNote>(
                            MaterialPageRoute(
                              builder: (_) => NoteEditorPage(
                                subjectId: note.subjectId,
                                subjectName: subject?.name ?? '课程速记',
                                existing: note,
                                onSave: ws.saveNote,
                              ),
                            ),
                          );
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 6,
                          ),
                          child: Row(
                            children: [
                              Icon(
                                note.isPinned
                                    ? Icons.push_pin
                                    : Icons.description_outlined,
                                size: 15,
                                color: note.isPinned
                                    ? cs.primary
                                    : cs.onSurfaceVariant,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  note.title,
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w500,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (subject != null) ...[
                                const SizedBox(width: 8),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      width: 6,
                                      height: 6,
                                      decoration: BoxDecoration(
                                        color: intToColor(subject.colorValue),
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 5),
                                    Text(
                                      subject.name,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: cs.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                              const SizedBox(width: 4),
                              Icon(
                                Icons.chevron_right,
                                size: 15,
                                color: cs.onSurfaceVariant.withValues(
                                  alpha: 0.7,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }
}

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../models/course.dart';
import '../../models/time_slot.dart';
import '../../models/workspace/workspace_models.dart';
import '../../providers/schedule_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../utils/constants.dart';
import '../../utils/time_utils.dart';
import '../course_detail_sheet.dart';
import '../settings_page.dart';
import 'subject_space_view.dart';
import 'task_event_sheet.dart';

/// 全新「今日总览」工作台页面：
/// - 顶部「此刻 / 下一节」实时焦点卡
/// - 窄屏流式单栏 / 宽屏双栏（左：今日日程时间线；右：DDL 与考试倒计时面板）
class TodayWorkspacePage extends StatelessWidget {
  const TodayWorkspacePage({super.key, this.onOpenSubject});

  final ValueChanged<String>? onOpenSubject;

  Future<void> _createTask(BuildContext context) async {
    final schedule = context.read<ScheduleProvider>();
    final ws = context.read<WorkspaceProvider>();
    final result = await TaskEventEditorSheet.show(
      context,
      semesterId: schedule.activeSetId,
      subjects: ws.subjects.map((s) => s.subject).toList(),
    );
    if (result == null || !context.mounted) return;
    await ws.saveTaskEvent(result);
  }

  Future<void> _editTask(BuildContext context, TaskEvent event) async {
    final ws = context.read<WorkspaceProvider>();
    final result = await TaskEventEditorSheet.show(
      context,
      semesterId: event.semesterId,
      subjects: ws.subjects.map((s) => s.subject).toList(),
      existing: event,
    );
    if (result == null || !context.mounted) return;
    await ws.saveTaskEvent(result);
  }

  void _openSubjectSpace(BuildContext context, String? subjectId) {
    if (subjectId == null || subjectId.isEmpty) return;
    if (onOpenSubject != null) {
      onOpenSubject!(subjectId);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => SubjectSpacePage(subjectId: subjectId)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final schedule = context.watch<ScheduleProvider>();
    final ws = context.watch<WorkspaceProvider>();
    final cs = Theme.of(context).colorScheme;

    if (!schedule.initialized) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final selectedDate = schedule.selectedDate;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final isToday = selectedDate == today;
    final teachingWeek = schedule.calculateTeachingWeekForDate(selectedDate);
    final dayCourses = schedule.getCoursesForDate(selectedDate);
    final todayCourses = schedule.getTodayCourses();
    final weekDay = '周${weekdayShortNames[selectedDate.weekday - 1]}';

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = isDesktopLayout(constraints.maxWidth);

        final header = Padding(
          padding: EdgeInsets.fromLTRB(
            Gap.xl,
            wide ? Gap.xl : Gap.md,
            Gap.xl,
            Gap.md,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${DateFormat('M月d日').format(selectedDate)} $weekDay',
                      style: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.4,
                        fontFeatures: tabularFigureFeatures,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${schedule.activeSet?.name ?? '当前学期'} · '
                      '${teachingWeek == null ? '假期 / 学期外' : '第 $teachingWeek 周'}',
                      style: TextStyle(
                        fontSize: 13,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (!isToday)
                TextButton.icon(
                  onPressed: () => schedule.setSelectedDate(today),
                  icon: const Icon(Icons.today_outlined, size: 17),
                  label: const Text('回今天'),
                ),
              FilledButton.tonalIcon(
                onPressed: () => _createTask(context),
                icon: const Icon(Icons.add_task_outlined, size: 18),
                label: const Text('记 DDL'),
              ),
              if (!wide) ...[
                const SizedBox(width: Gap.xs),
                IconButton(
                  tooltip: '设置',
                  icon: const Icon(Icons.settings_outlined),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const SettingsPage()),
                  ),
                ),
              ],
            ],
          ),
        );

        final dateStrip = _WeekDateStrip(
          selectedDate: selectedDate,
          today: today,
          onSelect: schedule.setSelectedDate,
        );

        final focusBanner = _NowNextBanner(
          courses: todayCourses,
          timeSlots: schedule.timeSlots,
          onOpenSubject: (id) => _openSubjectSpace(context, id),
        );

        final coursesSection = _DayScheduleList(
          courses: dayCourses,
          timeSlots: schedule.timeSlots,
          isToday: isToday,
          onTapCourse: (c) => CourseDetailBottomSheet.show(context, course: c),
        );

        final tasksSection = _UpcomingTasksPanel(
          tasks: ws.tasks,
          subjects: ws.subjects,
          onToggle: (t) async {
            await ws.toggleTaskDone(t);
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(t.isDone ? '已恢复为待办' : '已完成「${t.title}」'),
                action: SnackBarAction(
                  label: '撤销',
                  onPressed: () => ws.toggleTaskDone(t.copyWith(isDone: !t.isDone)),
                ),
              ),
            );
          },
          onEdit: (t) => _editTask(context, t),
          onDelete: (t) => ws.deleteTaskEvent(t.id),
          onCreate: () => _createTask(context),
        );

        if (wide) {
          // Windows 宽屏双栏：左今日课程时间线，右 DDL 与考试倒计时
          return Column(
            children: [
              header,
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(Gap.xl, 0, Gap.xl, Gap.xl),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        flex: 11,
                        child: ListView(
                          children: [
                            focusBanner,
                            const SizedBox(height: Gap.lg),
                            dateStrip,
                            const SizedBox(height: Gap.lg),
                            coursesSection,
                          ],
                        ),
                      ),
                      const SizedBox(width: Gap.xl),
                      Expanded(
                        flex: 9,
                        child: ListView(children: [tasksSection]),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        }

        // Android 手机流式单栏
        return SafeArea(
          child: Column(
            children: [
              header,
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(Gap.lg, 0, Gap.lg, Gap.xl),
                  children: [
                    focusBanner,
                    const SizedBox(height: Gap.md),
                    dateStrip,
                    const SizedBox(height: Gap.lg),
                    coursesSection,
                    const SizedBox(height: Gap.xl),
                    tasksSection,
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 顶部实时状态横幅：精准区分「正在上课（含进度）」「下一节课（含倒计时）」「今日轻松」。
class _NowNextBanner extends StatelessWidget {
  const _NowNextBanner({
    required this.courses,
    required this.timeSlots,
    required this.onOpenSubject,
  });

  final List<Course> courses;
  final List<TimeSlot> timeSlots;
  final ValueChanged<String?> onOpenSubject;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final now = DateTime.now();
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
      return Container(
        padding: const EdgeInsets.all(Gap.lg),
        decoration: BoxDecoration(
          color: ws.cardBg,
          borderRadius: BorderRadius.circular(AppRadius.md),
          border: Border.all(color: ws.subtleBorder, width: 0.75),
        ),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: ws.doneBg,
                borderRadius: BorderRadius.circular(AppRadius.sm),
              ),
              child: Icon(Icons.wb_sunny_outlined, color: ws.done, size: 20),
            ),
            const SizedBox(width: Gap.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    courses.isEmpty ? '今天没有课程安排' : '今日课程已全部结束',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    '适合整理课程速记、清一清 DDL 或刷几道错题',
                    style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    final accent = intToColor(active.colorValue);
    final isOngoing = ongoing != null;
    final statusText = isOngoing
        ? '正在上课 · 还有 $remainingMin 分钟下课'
        : untilStartMin < 60
        ? '下一节课 · $untilStartMin 分钟后开始'
        : '下一节课 · ${untilStartMin ~/ 60} 小时 ${untilStartMin % 60} 分钟后';

    return Material(
      color: ws.cardBg,
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.md),
        onTap: () => onOpenSubject(active.subjectId),
        child: Container(
          padding: const EdgeInsets.all(Gap.lg),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(
              color: accent.withValues(alpha: 0.45),
              width: 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: Gap.sm),
                  Expanded(
                    child: Text(
                      statusText,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: accent,
                        fontFeatures: tabularFigureFeatures,
                      ),
                    ),
                  ),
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
              const SizedBox(height: Gap.sm),
              Text(
                active.name,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.3,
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
                  fontSize: 13,
                  color: cs.onSurfaceVariant,
                  fontFeatures: tabularFigureFeatures,
                ),
              ),
              if (isOngoing) ...[
                const SizedBox(height: Gap.md),
                ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.full),
                  child: LinearProgressIndicator(
                    value: ongoingProgress.clamp(0.0, 1.0),
                    minHeight: 5,
                    color: accent,
                    backgroundColor: accent.withValues(alpha: 0.14),
                  ),
                ),
              ],
            ],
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
      padding: const EdgeInsets.symmetric(horizontal: Gap.sm, vertical: Gap.sm),
      decoration: BoxDecoration(
        color: ws.cardBg,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: ws.subtleBorder, width: 0.75),
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: '上一周',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.chevron_left, size: 18),
            onPressed: () =>
                onSelect(selectedDate.subtract(const Duration(days: 7))),
          ),
          for (var i = 0; i < 7; i++)
            Expanded(
              child: Builder(
                builder: (context) {
                  final date = monday.add(Duration(days: i));
                  final selected = date == selectedDate;
                  final isToday = date == today;
                  return InkWell(
                    onTap: () => onSelect(date),
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      decoration: BoxDecoration(
                        color: selected ? cs.primary : Colors.transparent,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                      ),
                      child: Column(
                        children: [
                          Text(
                            weekdayShortNames[i],
                            style: TextStyle(
                              fontSize: 11,
                              color: selected
                                  ? cs.onPrimary.withValues(alpha: 0.85)
                                  : cs.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${date.day}',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: (selected || isToday)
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
                  );
                },
              ),
            ),
          IconButton(
            tooltip: '下一周',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.chevron_right, size: 18),
            onPressed: () =>
                onSelect(selectedDate.add(const Duration(days: 7))),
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
                  '这一天没有排课',
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              ),
            ),
          )
        else
          for (final course in courses) ...[
            Builder(
              builder: (context) {
                final accent = intToColor(course.colorValue);
                final startTime = _timeFor(course.startPeriod, isStart: true);
                final endTime = _timeFor(course.endPeriod, isStart: false);
                return Card(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    onTap: () => onTapCourse(course),
                    child: Padding(
                      padding: const EdgeInsets.all(Gap.md),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 52,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  startTime.isEmpty
                                      ? '第${course.startPeriod}节'
                                      : startTime,
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w700,
                                    fontFeatures: tabularFigureFeatures,
                                  ),
                                ),
                                Text(
                                  endTime.isEmpty
                                      ? '至${course.endPeriod}节'
                                      : endTime,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: cs.onSurfaceVariant,
                                    fontFeatures: tabularFigureFeatures,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: Gap.md),
                          Container(
                            width: 3.5,
                            height: 40,
                            decoration: BoxDecoration(
                              color: accent,
                              borderRadius: BorderRadius.circular(
                                AppRadius.full,
                              ),
                            ),
                          ),
                          const SizedBox(width: Gap.md),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  course.name,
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
                                    if (course.room.isNotEmpty) course.room,
                                    if (course.teacher.isNotEmpty)
                                      course.teacher,
                                    '第 ${course.startPeriod}–${course.endPeriod} 节',
                                  ].join(' · '),
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: cs.onSurfaceVariant,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ),
                          ),
                          Icon(
                            Icons.chevron_right,
                            size: 18,
                            color: ws.subtleBorder,
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: Gap.sm),
          ],
      ],
    );
  }

  String _timeFor(int period, {required bool isStart}) {
    for (final slot in timeSlots) {
      if (slot.period == period) {
        return isStart ? slot.startTime : slot.endTime;
      }
    }
    return '';
  }
}

class _UpcomingTasksPanel extends StatelessWidget {
  const _UpcomingTasksPanel({
    required this.tasks,
    required this.subjects,
    required this.onToggle,
    required this.onEdit,
    required this.onDelete,
    required this.onCreate,
  });

  final List<TaskEvent> tasks;
  final List<SubjectSummary> subjects;
  final ValueChanged<TaskEvent> onToggle;
  final ValueChanged<TaskEvent> onEdit;
  final ValueChanged<TaskEvent> onDelete;
  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final subjectMap = {for (final s in subjects) s.subject.id: s.subject};
    final pendingCount = tasks.where((t) => !t.isDone).length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              'DDL 与考试倒计时 ($pendingCount 待办)',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: cs.onSurfaceVariant,
                fontFeatures: tabularFigureFeatures,
              ),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: onCreate,
              icon: const Icon(Icons.add, size: 16),
              label: const Text('新增'),
            ),
          ],
        ),
        const SizedBox(height: Gap.xs),
        if (tasks.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(Gap.xl),
              child: Column(
                children: [
                  Text(
                    '暂无待办 DDL 或考试',
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                  const SizedBox(height: Gap.xs),
                  Text(
                    '把作业截止和考试日期记下来，避免临考手忙脚乱',
                    style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          )
        else
          for (final task in tasks) ...[
            Builder(
              builder: (context) {
                final subj = task.subjectId != null
                    ? subjectMap[task.subjectId!]
                    : null;
                return TaskEventRowCard(
                  event: task,
                  subjectName: subj?.name,
                  subjectColor: subj != null
                      ? intToColor(subj.colorValue)
                      : null,
                  onToggleDone: () => onToggle(task),
                  onTap: () => onEdit(task),
                  onDelete: () => onDelete(task),
                );
              },
            ),
            const SizedBox(height: Gap.sm),
          ],
      ],
    );
  }
}

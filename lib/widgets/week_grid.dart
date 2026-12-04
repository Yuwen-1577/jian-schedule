import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/course.dart';
import '../models/time_slot.dart';
import '../providers/schedule_provider.dart';
import '../providers/settings_provider.dart';
import '../theme/app_theme.dart';
import '../utils/constants.dart';
import '../utils/time_utils.dart';
import '../pages/course_edit_page.dart';
import '../pages/course_detail_sheet.dart';
import '../pages/time_setting_page.dart';
import 'course_card.dart';
import 'time_column.dart';

class WeekGrid extends StatefulWidget {
  final int week;
  final String? selectedCourseId;
  final ValueChanged<Course>? onSelectCourse;
  final void Function(Course course, Offset globalPosition)?
  onSecondaryTapCourse;

  /// 可选时钟注入（用于单元测试验证跨分钟/跨天自动刷新，P2-4.2）。
  final DateTime Function()? clock;

  const WeekGrid({
    super.key,
    required this.week,
    this.selectedCourseId,
    this.onSelectCourse,
    this.onSecondaryTapCourse,
    this.clock,
  });

  @override
  State<WeekGrid> createState() => _WeekGridState();
}

class _WeekGridState extends State<WeekGrid> with WidgetsBindingObserver {
  late DateTime _now;
  Timer? _clockTimer;

  DateTime _currentTime() => (widget.clock ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _now = _currentTime();
    // 每分钟刷新当前时间线与“今天”列高亮，并配合应用回到前台立即校准（P2-4.2）
    _clockTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (!mounted) return;
      final next = _currentTime();
      if (next.minute != _now.minute ||
          next.hour != _now.hour ||
          next.day != _now.day ||
          next.month != _now.month ||
          next.year != _now.year) {
        setState(() => _now = next);
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      setState(() => _now = _currentTime());
    }
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ScheduleProvider>();
    final timeSlots = provider.timeSlots;
    final showWeekends = context.watch<SettingsProvider>().showWeekends;
    final days = showWeekends ? 7 : 5;

    if (timeSlots.isEmpty) {
      return _EmptyGridState(
        icon: Icons.schedule_outlined,
        title: '还没有上课时间',
        message: '先设置每节课的起止时间，课表才能正确排列。',
        actionLabel: '设置上课时间',
        onAction: () => Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const TimeSettingPage()),
        ),
      );
    }

    const periodHeight = ScheduleDim.periodHeight;

    final semesterStart = provider.semesterStart;
    final monday = semesterStart.add(Duration(days: (widget.week - 1) * 7));
    final month = monday.month;
    final hasVisibleCourses = List.generate(
      days,
      (index) => provider.getCoursesForDay(widget.week, index + 1),
    ).any((courses) => courses.isNotEmpty);

    return LayoutBuilder(
      builder: (context, constraints) {
        final availWidth =
            (constraints.maxWidth - ScheduleDim.timeColumnWidth).clamp(
              160.0,
              double.infinity,
            );
        final desktopDensity = availWidth >= 520;
        return Column(
          children: [
            // 固定的顶部表头
            Row(
              children: [
                _CornerHeader(month: month),
                Expanded(
                  child: _DayHeader(
                    days: days,
                    monday: monday,
                    desktopDensity: desktopDensity,
                    now: _now,
                  ),
                ),
              ],
            ),
            // 可随主体滚动的课表与时间轴
            Expanded(
              child: hasVisibleCourses
                  ? SingleChildScrollView(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          TimeColumn(
                            timeSlots: timeSlots,
                            periodHeight: periodHeight,
                          ),
                          Expanded(
                            child: SizedBox(
                              height: periodHeight * timeSlots.length,
                              child: _GridBody(
                                week: widget.week,
                                monday: monday,
                                days: days,
                                timeSlots: timeSlots,
                                periodHeight: periodHeight,
                                availWidth: availWidth,
                                provider: provider,
                                now: _now,
                                selectedCourseId: widget.selectedCourseId,
                                onSelectCourse: widget.onSelectCourse,
                                onSecondaryTapCourse:
                                    widget.onSecondaryTapCourse,
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  : _EmptyGridState(
                      icon: Icons.event_available_outlined,
                      title: '第${widget.week}周还没有课程',
                      message: provider.courses.isEmpty
                          ? '点击上方新建课程，或从 WakeUp 导出文件 (.bin)、AI 识图导入课表。'
                          : '这一周暂时空闲，可以切换周次或添加临时课程。',
                      actionLabel: '添加课程',
                      onAction: () => CourseEditBottomSheet.show(context),
                    ),
            ),
          ],
        );
      },
    );
  }
}

class _CornerHeader extends StatelessWidget {
  final int month;
  const _CornerHeader({required this.month});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Container(
      width: ScheduleDim.timeColumnWidth,
      height: ScheduleDim.dayHeaderHeight,
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(
          right: BorderSide(color: ws.subtleBorder, width: 0.75),
          bottom: BorderSide(color: ws.subtleBorder, width: 0.75),
        ),
      ),
      alignment: Alignment.center,
      child: Text(
        '$month月',
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: cs.onSurfaceVariant,
          fontFeatures: tabularFigureFeatures,
        ),
      ),
    );
  }
}

class _DayHeader extends StatelessWidget {
  final int days;
  final DateTime monday;
  final bool desktopDensity;
  final DateTime now;

  const _DayHeader({
    required this.days,
    required this.monday,
    required this.desktopDensity,
    required this.now,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final today = DateTime(now.year, now.month, now.day);

    return Container(
      height: ScheduleDim.dayHeaderHeight,
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(bottom: BorderSide(color: ws.subtleBorder, width: 0.75)),
      ),
      child: Row(
        children: List.generate(days, (i) {
          final date = monday.add(Duration(days: i));
          final isToday = date == today;
          final isWeekend = i >= 5;
          return Expanded(
            child: Semantics(
              header: true,
              label:
                  '${date.month}月${date.day}日，${weekdayNames[i]}${isToday ? '，今天' : ''}',
              child: Container(
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: isToday
                      ? cs.primary.withValues(alpha: 0.04)
                      : (isWeekend
                            ? cs.onSurface.withValues(alpha: 0.014)
                            : Colors.transparent),
                  border: i < days - 1
                      ? Border(
                          right: BorderSide(
                            color: ws.subtleBorder.withValues(alpha: 0.7),
                            width: 0.75,
                          ),
                        )
                      : null,
                ),
                child: desktopDensity
                    // 桌面端 Notion Calendar 单行日期表头：周四 [27]
                    ? Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            weekdayNames[i],
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: isToday
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: isToday ? cs.primary : cs.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Container(
                            width: 24,
                            height: 24,
                            alignment: Alignment.center,
                            decoration: isToday
                                ? BoxDecoration(
                                    color: cs.primary,
                                    shape: BoxShape.circle,
                                  )
                                : null,
                            child: Text(
                              '${date.day}',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: isToday
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: isToday ? cs.onPrimary : cs.onSurface,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                          ),
                        ],
                      )
                    // 手机端双行紧凑表头
                    : Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            weekdayShortNames[i],
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              color: isToday ? cs.primary : cs.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Container(
                            width: 22,
                            height: 22,
                            alignment: Alignment.center,
                            decoration: isToday
                                ? BoxDecoration(
                                    color: cs.primary,
                                    shape: BoxShape.circle,
                                  )
                                : null,
                            child: Text(
                              '${date.day}',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: isToday
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: isToday ? cs.onPrimary : cs.onSurface,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
            ),
          );
        }),
      ),
    );
  }
}

class _EmptyGridState extends StatelessWidget {
  const _EmptyGridState({
    required this.icon,
    required this.title,
    required this.message,
    required this.actionLabel,
    required this.onAction,
  });

  final IconData icon;
  final String title;
  final String message;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 340),
        child: Padding(
          padding: const EdgeInsets.all(Gap.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 36, color: cs.primary.withValues(alpha: 0.75)),
              const SizedBox(height: Gap.md),
              Text(
                title,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: Gap.xs),
              Text(
                message,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  color: cs.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: Gap.lg),
              FilledButton.icon(
                onPressed: onAction,
                icon: const Icon(Icons.add, size: 17),
                label: Text(actionLabel),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GridBody extends StatefulWidget {
  final int week;
  final DateTime monday;
  final int days;
  final List<TimeSlot> timeSlots;
  final double periodHeight;
  final double availWidth;
  final ScheduleProvider provider;
  final DateTime now;
  final String? selectedCourseId;
  final ValueChanged<Course>? onSelectCourse;
  final void Function(Course course, Offset globalPosition)?
  onSecondaryTapCourse;

  const _GridBody({
    required this.week,
    required this.monday,
    required this.days,
    required this.timeSlots,
    required this.periodHeight,
    required this.availWidth,
    required this.provider,
    required this.now,
    this.selectedCourseId,
    this.onSelectCourse,
    this.onSecondaryTapCourse,
  });

  @override
  State<_GridBody> createState() => _GridBodyState();
}

class _GridBodyState extends State<_GridBody> {
  int? _dragDay;
  int? _dragStartPeriod;
  int? _dragEndPeriod;

  /// 计算当前时刻在当日列中的纵坐标（若正在本周且处于课表时间范围内）。
  (int dayIndex, double yOffset)? _computeNowLine() {
    final now = widget.now;
    final today = DateTime(now.year, now.month, now.day);
    final diff = today.difference(widget.monday).inDays;
    if (diff < 0 || diff >= widget.days) return null;

    final nowMin = now.hour * 60 + now.minute;
    for (int i = 0; i < widget.timeSlots.length; i++) {
      final slot = widget.timeSlots[i];
      final start = TimeUtils.parseMinutes(slot.startTime);
      final end = TimeUtils.parseMinutes(slot.endTime);
      if (end <= start) continue;
      if (nowMin >= start && nowMin <= end) {
        final fraction = (nowMin - start) / (end - start);
        return (diff, (i + fraction) * widget.periodHeight);
      }
      if (i + 1 < widget.timeSlots.length) {
        final nextStart = TimeUtils.parseMinutes(
          widget.timeSlots[i + 1].startTime,
        );
        if (nowMin > end && nowMin < nextStart) {
          return (diff, (i + 1) * widget.periodHeight);
        }
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final totalHeight = widget.periodHeight * widget.timeSlots.length;
    final colWidth = widget.availWidth / widget.days;
    final now = widget.now;
    final today = DateTime(now.year, now.month, now.day);
    final nowLine = _computeNowLine();

    return SizedBox(
      height: totalHeight,
      child: Stack(
        children: [
          // 列底色（今日淡暖高亮 + 周末微灰）+ 垂直日分隔线
          Positioned.fill(
            child: Row(
              children: List.generate(widget.days, (col) {
                final date = widget.monday.add(Duration(days: col));
                final isToday = date == today;
                final isWeekend = col >= 5;
                return Expanded(
                  child: Container(
                    decoration: BoxDecoration(
                      color: isToday
                          ? cs.primary.withValues(alpha: 0.028)
                          : (isWeekend
                                ? cs.onSurface.withValues(alpha: 0.014)
                                : Colors.transparent),
                      border: col < widget.days - 1
                          ? Border(
                              right: BorderSide(
                                color: ws.subtleBorder.withValues(alpha: 0.6),
                                width: 0.75,
                              ),
                            )
                          : null,
                    ),
                  ),
                );
              }),
            ),
          ),

          // 水平节次网格线
          ...List.generate(widget.timeSlots.length, (row) {
            return Positioned(
              top: row * widget.periodHeight,
              left: 0,
              right: 0,
              height: widget.periodHeight,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: ws.subtleBorder.withValues(alpha: 0.55),
                      width: 0.5,
                    ),
                  ),
                ),
              ),
            );
          }),

          // 铺满网格用于接收拖拽（触屏长按框选 + 桌面双击空白格快速新建）
          Positioned.fill(
            child: Row(
              children: List.generate(widget.days, (col) {
                final d = col + 1;
                return Expanded(
                  child: DragTarget<Course>(
                    onWillAcceptWithDetails: (details) => true,
                    onAcceptWithDetails: (details) async {
                      final RenderBox box =
                          context.findRenderObject() as RenderBox;
                      final localOffset = box.globalToLocal(details.offset);
                      final droppedStartPeriod =
                          (localOffset.dy / widget.periodHeight).floor() + 1;
                      final course = details.data;

                      final maxPeriodCount = widget.timeSlots.length;
                      if (maxPeriodCount <= 0) return;
                      final safeDuration = course.duration.clamp(
                        1,
                        maxPeriodCount,
                      );
                      final maxStart = (maxPeriodCount - safeDuration + 1)
                          .clamp(1, maxPeriodCount);
                      final s = droppedStartPeriod.clamp(1, maxStart);
                      if (course.day == d &&
                          course.startPeriod == s &&
                          course.duration == safeDuration) {
                        return;
                      }

                      final newCourse = course.copyWith(
                        day: d,
                        startPeriod: s,
                        duration: safeDuration,
                        activeWeeks: List.from(course.activeWeeks),
                      );

                      final dayCourses = widget.provider
                          .getCoursesForDay(widget.week, d)
                          .where((c) => c.id != course.id)
                          .toList();
                      final hasConflict = dayCourses.any(
                        (c) => overlaps(c, newCourse),
                      );

                      if (hasConflict) {
                        final allow = await showDialog<bool>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                            title: const Text('课程时间冲突'),
                            content: const Text('您拖放的时间段已经有课程了。是否继续创建并形成堆叠卡片？'),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx, false),
                                child: const Text('取消'),
                              ),
                              TextButton(
                                onPressed: () => Navigator.pop(ctx, true),
                                style: TextButton.styleFrom(
                                  foregroundColor: cs.primary,
                                ),
                                child: const Text('继续'),
                              ),
                            ],
                          ),
                        );
                        if (allow != true) return;
                      }

                      widget.provider.updateCourse(newCourse);
                    },
                    builder: (context, candidateData, rejectedData) {
                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onDoubleTapDown: (details) {
                          final period =
                              (details.localPosition.dy / widget.periodHeight)
                                  .floor() +
                              1;
                          final clamped = period.clamp(
                            1,
                            widget.timeSlots.length,
                          );
                          final duration =
                              clamped + 1 <= widget.timeSlots.length ? 2 : 1;
                          CourseEditBottomSheet.show(
                            context,
                            day: d,
                            startPeriod: clamped,
                            duration: duration,
                          );
                        },
                        onLongPressStart: (details) {
                          setState(() {
                            _dragDay = d;
                            _dragStartPeriod =
                                (details.localPosition.dy / widget.periodHeight)
                                    .floor() +
                                1;
                            _dragEndPeriod = _dragStartPeriod;
                          });
                        },
                        onLongPressMoveUpdate: (details) {
                          if (_dragDay == d && _dragStartPeriod != null) {
                            setState(() {
                              final period =
                                  (details.localPosition.dy /
                                          widget.periodHeight)
                                      .floor() +
                                  1;
                              _dragEndPeriod = period.clamp(
                                _dragStartPeriod!,
                                widget.timeSlots.length,
                              );
                            });
                          }
                        },
                        onLongPressEnd: (details) async {
                          if (_dragDay != d ||
                              _dragStartPeriod == null ||
                              _dragEndPeriod == null) {
                            return;
                          }

                          final s = _dragStartPeriod!;
                          final e = _dragEndPeriod!;
                          final duration = e - s + 1;

                          setState(() {
                            _dragDay = null;
                            _dragStartPeriod = null;
                            _dragEndPeriod = null;
                          });

                          final newCourse = Course(
                            id: '',
                            name: '',
                            room: '',
                            teacher: '',
                            day: d,
                            startPeriod: s,
                            duration: duration,
                            activeWeeks: [widget.week],
                            colorValue: 0,
                            note: '',
                            scheduleSetId: '',
                          );
                          final dayCourses = widget.provider.getCoursesForDay(
                            widget.week,
                            d,
                          );
                          final hasConflict = dayCourses.any(
                            (c) => overlaps(c, newCourse),
                          );

                          if (hasConflict) {
                            final allow = await showDialog<bool>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                title: const Text('课程时间冲突'),
                                content: const Text(
                                  '您选中的时间段已经有课程了。是否继续创建并形成堆叠卡片？',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, false),
                                    child: const Text('取消'),
                                  ),
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, true),
                                    style: TextButton.styleFrom(
                                      foregroundColor: cs.primary,
                                    ),
                                    child: const Text('继续'),
                                  ),
                                ],
                              ),
                            );
                            if (allow != true) return;
                          }

                          if (context.mounted) {
                            CourseEditBottomSheet.show(
                              context,
                              day: d,
                              startPeriod: s,
                              duration: duration,
                            );
                          }
                        },
                        child: Stack(
                          children: [
                            if (_dragDay == d &&
                                _dragStartPeriod != null &&
                                _dragEndPeriod != null)
                              Positioned(
                                top:
                                    (_dragStartPeriod! - 1) *
                                    widget.periodHeight,
                                left: 2,
                                right: 2,
                                height:
                                    (_dragEndPeriod! - _dragStartPeriod! + 1) *
                                    widget.periodHeight,
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: cs.primary.withValues(alpha: 0.16),
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                      color: cs.primary.withValues(alpha: 0.5),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                );
              }),
            ),
          ),

          // 课程卡片 (分组渲染，支持横滑切牌)
          ..._buildCourseCards(context, colWidth),

          // 实时当前时间指示线（仅在本周的今日列显示）
          if (nowLine != null)
            Positioned(
              left: nowLine.$1 * colWidth - 3,
              top: (nowLine.$2 - 3.5).clamp(0.0, totalHeight - 7),
              width: colWidth + 3,
              child: IgnorePointer(
                child: Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: cs.primary,
                        shape: BoxShape.circle,
                      ),
                    ),
                    Expanded(child: Container(height: 1.5, color: cs.primary)),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> _buildCourseCards(BuildContext context, double colWidth) {
    final widgets = <Widget>[];

    for (int d = 1; d <= widget.days; d++) {
      final dayCourses = widget.provider.getCoursesForDay(widget.week, d);
      if (dayCourses.isEmpty) continue;

      final placements = calculatePlacements(dayCourses);
      final groups = _groupPlacements(placements);

      for (final group in groups) {
        widgets.add(
          Positioned(
            left: (d - 1) * colWidth + 2.0,
            top: 0,
            bottom: 0,
            width: colWidth - 4.0,
            child: _StackedCourseGroup(
              group: group,
              colWidth: colWidth,
              periodHeight: widget.periodHeight,
              parentContext: context,
              selectedCourseId: widget.selectedCourseId,
              onSelectCourse: widget.onSelectCourse,
              onSecondaryTapCourse: widget.onSecondaryTapCourse,
            ),
          ),
        );
      }
    }

    return widgets;
  }

  List<List<CoursePlacement>> _groupPlacements(
    List<CoursePlacement> placements,
  ) {
    if (placements.isEmpty) return [];
    final sorted = List<CoursePlacement>.from(placements)
      ..sort((a, b) => a.course.startPeriod.compareTo(b.course.startPeriod));

    final groups = <List<CoursePlacement>>[];
    List<CoursePlacement> currentGroup = [sorted.first];
    int currentMaxEnd =
        sorted.first.course.startPeriod + sorted.first.course.duration;

    for (int i = 1; i < sorted.length; i++) {
      final p = sorted[i];
      if (p.course.startPeriod < currentMaxEnd) {
        currentGroup.add(p);
        if (p.course.startPeriod + p.course.duration > currentMaxEnd) {
          currentMaxEnd = p.course.startPeriod + p.course.duration;
        }
      } else {
        groups.add(currentGroup);
        currentGroup = [p];
        currentMaxEnd = p.course.startPeriod + p.course.duration;
      }
    }
    groups.add(currentGroup);
    return groups;
  }
}

class _StackedCourseGroup extends StatefulWidget {
  final List<CoursePlacement> group;
  final double colWidth;
  final double periodHeight;
  final BuildContext parentContext;
  final String? selectedCourseId;
  final ValueChanged<Course>? onSelectCourse;
  final void Function(Course course, Offset globalPosition)?
  onSecondaryTapCourse;

  const _StackedCourseGroup({
    required this.group,
    required this.colWidth,
    required this.periodHeight,
    required this.parentContext,
    this.selectedCourseId,
    this.onSelectCourse,
    this.onSecondaryTapCourse,
  });

  @override
  State<_StackedCourseGroup> createState() => _StackedCourseGroupState();
}

class _StackedCourseGroupState extends State<_StackedCourseGroup> {
  int _topIndex = 0;

  @override
  void didUpdateWidget(covariant _StackedCourseGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_topIndex >= widget.group.length) {
      _topIndex = 0;
    }
  }

  @override
  Widget build(BuildContext context) {
    final sorted = List<CoursePlacement>.from(widget.group);
    final topP = sorted.removeAt(_topIndex);
    sorted.add(topP);

    final width = widget.colWidth - 4.0;
    final animationDuration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 200);

    return GestureDetector(
      behavior: HitTestBehavior.deferToChild,
      onHorizontalDragEnd: (details) {
        if (widget.group.length <= 1) return;
        if (details.primaryVelocity! > 0) {
          setState(
            () => _topIndex =
                (_topIndex - 1 + widget.group.length) % widget.group.length,
          );
        } else if (details.primaryVelocity! < 0) {
          setState(() => _topIndex = (_topIndex + 1) % widget.group.length);
        }
      },
      child: Stack(
        clipBehavior: Clip.none,
        children: sorted.map((p) {
          final isTop = p == topP;
          final leftOffset = isTop ? 0.0 : p.colOffset * 8.0;
          final topOffset = isTop ? 0.0 : p.colOffset * 4.0;
          final scale = isTop ? 1.0 : 0.93;
          final opacity = isTop ? 1.0 : 0.8;

          final top =
              (p.course.startPeriod - 1) * widget.periodHeight + topOffset;
          final height = p.course.duration * widget.periodHeight - 2.0;

          return AnimatedPositioned(
            key: ValueKey(p.course.id),
            duration: animationDuration,
            curve: Curves.easeOutCubic,
            left: leftOffset,
            top: top,
            child: AnimatedScale(
              duration: animationDuration,
              curve: Curves.easeOutCubic,
              scale: scale,
              child: AnimatedOpacity(
                duration: animationDuration,
                opacity: opacity,
                child: CourseCard(
                  course: p.course,
                  width: width,
                  height: height,
                  selected: widget.selectedCourseId == p.course.id,
                  stackCount: isTop ? widget.group.length : null,
                  onSecondaryTap: widget.onSecondaryTapCourse != null
                      ? (pos) => widget.onSecondaryTapCourse!(p.course, pos)
                      : null,
                  onTap: () {
                    if (!isTop) {
                      setState(() => _topIndex = widget.group.indexOf(p));
                    } else if (widget.onSelectCourse != null) {
                      widget.onSelectCourse!(p.course);
                    } else {
                      CourseDetailBottomSheet.show(
                        widget.parentContext,
                        course: p.course,
                      );
                    }
                  },
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }
}

class CoursePlacement {
  final Course course;
  final int colOffset;
  final int totalCols;
  const CoursePlacement(this.course, this.colOffset, this.totalCols);
}

@visibleForTesting
bool overlaps(Course a, Course b) {
  return a.startPeriod < b.startPeriod + b.duration &&
      a.startPeriod + a.duration > b.startPeriod;
}

@visibleForTesting
List<CoursePlacement> calculatePlacements(List<Course> courses) {
  if (courses.isEmpty) return [];
  final cols = <int, List<Course>>{};

  for (final c in courses) {
    int col = 0;
    while (true) {
      cols.putIfAbsent(col, () => []);
      final hasOverlap = cols[col]!.any((e) => overlaps(c, e));
      if (!hasOverlap) {
        cols[col]!.add(c);
        break;
      }
      col++;
    }
  }

  final result = <CoursePlacement>[];
  final total = cols.length;
  for (final e in cols.entries) {
    for (final c in e.value) {
      result.add(CoursePlacement(c, e.key, total));
    }
  }
  return result;
}

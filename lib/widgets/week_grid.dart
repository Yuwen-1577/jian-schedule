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
import 'app_toast.dart';
import 'course_card.dart';
import 'time_column.dart';

class WeekGrid extends StatefulWidget {
  final int week;
  final String? selectedCourseId;
  final ValueChanged<Course>? onSelectCourse;
  final ValueChanged<String>? onOpenSubject;
  final void Function(Course course, Offset globalPosition)?
  onSecondaryTapCourse;

  /// 可选时钟注入（用于单元测试验证跨分钟/跨天自动刷新，P2-4.2）。
  final DateTime Function()? clock;

  const WeekGrid({
    super.key,
    required this.week,
    this.selectedCourseId,
    this.onSelectCourse,
    this.onOpenSubject,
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

    final textScale = MediaQuery.textScalerOf(context).scale(1.0).clamp(
      1.0,
      1.35,
    );
    final shortLandscape = MediaQuery.sizeOf(context).height < 480;
    final basePeriodHeight = shortLandscape ? 48.0 : ScheduleDim.periodHeight;
    final periodHeight = basePeriodHeight * textScale;
    final dayHeaderHeight =
        (shortLandscape ? 38.0 : ScheduleDim.dayHeaderHeight) * textScale;
    final timeColWidth = ScheduleDim.timeColumnWidth * (1 + (textScale - 1) * 0.6);

    final semesterStart = provider.semesterStart;
    final monday = semesterStart.add(Duration(days: (widget.week - 1) * 7));
    final month = monday.month;
    final hasVisibleCourses = List.generate(
      days,
      (index) => provider.getCoursesForDay(widget.week, index + 1),
    ).any((courses) => courses.isNotEmpty);

    return LayoutBuilder(
      builder: (context, constraints) {
        final availWidth = (constraints.maxWidth - timeColWidth).clamp(
          160.0,
          double.infinity,
        );
        final desktopDensity = availWidth >= 520;
        return Column(
          children: [
            // 固定的顶部表头
            Row(
              children: [
                _CornerHeader(
                  month: month,
                  width: timeColWidth,
                  height: dayHeaderHeight,
                ),
                Expanded(
                  child: _DayHeader(
                    days: days,
                    monday: monday,
                    desktopDensity: desktopDensity,
                    height: dayHeaderHeight,
                    now: _now,
                  ),
                ),
              ],
            ),
            // 可随主体滚动的课表与时间轴（空周仍保留交互网格，支持点击/双击/长按直接建课）
            Expanded(
              child: Stack(
                children: [
                  SingleChildScrollView(
                    padding: const EdgeInsets.only(bottom: 72),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        TimeColumn(
                          timeSlots: timeSlots,
                          periodHeight: periodHeight,
                          width: timeColWidth,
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
                              onOpenSubject: widget.onOpenSubject,
                              onSecondaryTapCourse: widget.onSecondaryTapCourse,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!hasVisibleCourses &&
                      (constraints.maxHeight - dayHeaderHeight) >= 110)
                    Positioned(
                      left: timeColWidth + 8,
                      right: 12,
                      bottom: 18,
                      child: Center(
                        child: _EmptyWeekFloatingBanner(
                          week: widget.week,
                          isCompletelyEmpty: provider.courses.isEmpty,
                          onAddCourse: () => CourseEditBottomSheet.show(
                            context,
                            initialWeeks: widget.week > 16
                                ? [widget.week]
                                : null,
                          ),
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
}

class _CornerHeader extends StatelessWidget {
  final int month;
  final double width;
  final double height;
  const _CornerHeader({
    required this.month,
    this.width = ScheduleDim.timeColumnWidth,
    this.height = ScheduleDim.dayHeaderHeight,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(
          right: BorderSide(color: ws.subtleBorder, width: 0.75),
          bottom: BorderSide(color: ws.subtleBorder, width: 0.75),
        ),
      ),
      alignment: Alignment.center,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          '$month月',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
            fontFeatures: tabularFigureFeatures,
          ),
        ),
      ),
    );
  }
}

class _DayHeader extends StatelessWidget {
  final int days;
  final DateTime monday;
  final bool desktopDensity;
  final double height;
  final DateTime now;

  const _DayHeader({
    required this.days,
    required this.monday,
    required this.desktopDensity,
    this.height = ScheduleDim.dayHeaderHeight,
    required this.now,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final today = DateTime(now.year, now.month, now.day);

    return Container(
      height: height,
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
              child: ExcludeSemantics(
                child: Container(
                  alignment: Alignment.center,
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  decoration: BoxDecoration(
                    color: isToday
                        ? cs.primary.withValues(alpha: 0.05)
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
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: desktopDensity
                        // 桌面端 Notion Calendar 单行日期表头：周四 [27]
                        ? Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                weekdayNames[i],
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: isToday
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: isToday
                                      ? cs.primary
                                      : cs.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Container(
                                constraints: const BoxConstraints(
                                  minWidth: 24,
                                  minHeight: 24,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                ),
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
                                    color: isToday
                                        ? cs.onPrimary
                                        : cs.onSurface,
                                    fontFeatures: tabularFigureFeatures,
                                  ),
                                ),
                              ),
                            ],
                          )
                        // 手机端双行紧凑表头
                        : Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                weekdayShortNames[i],
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w500,
                                  color: isToday
                                      ? cs.primary
                                      : cs.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(height: 1),
                              Container(
                                constraints: const BoxConstraints(
                                  minWidth: 22,
                                  minHeight: 22,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 3,
                                ),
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
                                    color: isToday
                                        ? cs.onPrimary
                                        : cs.onSurface,
                                    fontFeatures: tabularFigureFeatures,
                                  ),
                                ),
                              ),
                            ],
                          ),
                  ),
                ),
              ),
            ),
          );
        }),
      ),
    );
  }
}

/// 空周时底部轻量悬浮引导条：不遮挡网格，用户可直接单击空白格建课或点击按钮添加。
class _EmptyWeekFloatingBanner extends StatelessWidget {
  const _EmptyWeekFloatingBanner({
    required this.week,
    required this.isCompletelyEmpty,
    required this.onAddCourse,
  });

  final int week;
  final bool isCompletelyEmpty;
  final VoidCallback onAddCourse;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Material(
      color: Colors.transparent,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: ws.cardBg.withValues(alpha: 0.96),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: ws.subtleBorder),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.08),
                blurRadius: 16,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.event_available_outlined,
                size: 20,
                color: cs.primary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '第$week周暂无课程',
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      isCompletelyEmpty
                          ? '单击空白格预览（再点/双击新建），或导入 WakeUp (.bin)'
                          : '单击空白格预览，再次点击或双击快速添加课程',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              FilledButton.tonalIcon(
                onPressed: onAddCourse,
                icon: const Icon(Icons.add, size: 15),
                label: const Text('添加'),
              ),
            ],
          ),
        ),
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
  final ValueChanged<String>? onOpenSubject;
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
    this.onOpenSubject,
    this.onSecondaryTapCourse,
  });

  @override
  State<_GridBody> createState() => _GridBodyState();
}

class _GridBodyState extends State<_GridBody> {
  int? _dragDay;
  int? _dragStartPeriod;
  int? _dragEndPeriod;

  // 单击空白格轻量幽灵预览状态（点一下预选，点幽灵块确认建课）
  int? _ghostDay;
  int? _ghostStartPeriod;
  int _ghostDuration = 2;

  void _clearGhost() {
    if (_ghostDay != null) {
      setState(() {
        _ghostDay = null;
        _ghostStartPeriod = null;
      });
    }
  }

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
                          (localOffset.dy / widget.periodHeight).round() + 1;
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

                      final previousCourse = course;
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

                      try {
                        await widget.provider.updateCourse(newCourse);
                        if (!context.mounted) return;
                        final endP = s + safeDuration - 1;
                        AppToast.show(
                          context,
                          '已调课至${weekdayNames[d - 1]} 第$s-$endP节',
                          actionLabel: '撤销',
                          duration: const Duration(seconds: 4),
                          onAction: () =>
                              widget.provider.updateCourse(previousCourse),
                        );
                      } catch (e) {
                        if (context.mounted) {
                          AppToast.show(context, '调课保存失败：$e', isError: true);
                        }
                      }
                    },
                    builder: (context, candidateData, rejectedData) {
                      return GestureDetector(
                        excludeFromSemantics: true,
                        behavior: HitTestBehavior.opaque,
                        onTapUp: (details) {
                          if (widget.timeSlots.isEmpty) return;
                          final period =
                              ((details.localPosition.dy / widget.periodHeight)
                                          .floor() +
                                      1)
                                  .clamp(1, widget.timeSlots.length);
                          if (_ghostDay == d && _ghostStartPeriod == period) {
                            _clearGhost();
                            return;
                          }
                          final maxDur = widget.timeSlots.length - period + 1;
                          setState(() {
                            _ghostDay = d;
                            _ghostStartPeriod = period;
                            _ghostDuration = maxDur >= 2 ? 2 : 1;
                          });
                        },
                        onDoubleTapDown: (details) {
                          _clearGhost();
                          if (widget.timeSlots.isEmpty) return;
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
                            initialWeeks: widget.week > 16
                                ? [widget.week]
                                : null,
                          );
                        },
                        onLongPressStart: (details) {
                          _clearGhost();
                          if (widget.timeSlots.isEmpty) return;
                          final clampedStart =
                              ((details.localPosition.dy / widget.periodHeight)
                                          .floor() +
                                      1)
                                  .clamp(1, widget.timeSlots.length);
                          setState(() {
                            _dragDay = d;
                            _dragStartPeriod = clampedStart;
                            _dragEndPeriod = clampedStart;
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
                              initialWeeks: widget.week > 16
                                  ? [widget.week]
                                  : null,
                            );
                          }
                        },
                        child: Stack(
                          children: [
                            if (_ghostDay == d && _ghostStartPeriod != null)
                              Positioned(
                                top:
                                    (_ghostStartPeriod! - 1) *
                                    widget.periodHeight,
                                left: 2,
                                right: 2,
                                height: _ghostDuration * widget.periodHeight,
                                child: Material(
                                  color: Colors.transparent,
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(6),
                                    onTap: () {
                                      final startP = _ghostStartPeriod!;
                                      final dur = _ghostDuration;
                                      _clearGhost();
                                      CourseEditBottomSheet.show(
                                        context,
                                        day: d,
                                        startPeriod: startP,
                                        duration: dur,
                                        initialWeeks: widget.week > 16
                                            ? [widget.week]
                                            : null,
                                      );
                                    },
                                    child: Container(
                                      padding: const EdgeInsets.all(4),
                                      decoration: BoxDecoration(
                                        color: cs.primary.withValues(
                                          alpha: 0.14,
                                        ),
                                        borderRadius: BorderRadius.circular(6),
                                        border: Border.all(
                                          color: cs.primary,
                                          width: 1.25,
                                        ),
                                      ),
                                      child: Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          Icon(
                                            Icons.add_rounded,
                                            size: 16,
                                            color: cs.primary,
                                          ),
                                          FittedBox(
                                            fit: BoxFit.scaleDown,
                                            child: Text(
                                              '第$_ghostStartPeriod-${_ghostStartPeriod! + _ghostDuration - 1}节',
                                              style: TextStyle(
                                                fontSize: 10.5,
                                                fontWeight: FontWeight.w600,
                                                color: cs.primary,
                                                fontFeatures:
                                                    tabularFigureFeatures,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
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
              onOpenSubject: widget.onOpenSubject,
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
  final ValueChanged<String>? onOpenSubject;
  final void Function(Course course, Offset globalPosition)?
  onSecondaryTapCourse;

  const _StackedCourseGroup({
    required this.group,
    required this.colWidth,
    required this.periodHeight,
    required this.parentContext,
    this.selectedCourseId,
    this.onSelectCourse,
    this.onOpenSubject,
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
    // 外部选中某门重叠课（如侧栏/右键/弹窗切换）时同步将其置顶
    final selId = widget.selectedCourseId;
    if (selId != null && selId != oldWidget.selectedCourseId) {
      final idx = widget.group.indexWhere((p) => p.course.id == selId);
      if (idx != -1 && idx != _topIndex) {
        _topIndex = idx;
      }
    }
  }

  Future<void> _showOverlapPicker(BuildContext context) async {
    final cs = Theme.of(context).colorScheme;
    final pickedIdx = await showDialog<int>(
      context: widget.parentContext,
      builder: (ctx) => AlertDialog(
        title: Text('选择重叠课程（共 ${widget.group.length} 门）'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360, maxHeight: 320),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (int i = 0; i < widget.group.length; i++) ...[
                  Builder(
                    builder: (_) {
                      final c = widget.group[i].course;
                      final isCurrent = i == _topIndex;
                      return ListTile(
                        dense: true,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        leading: Container(
                          width: 10,
                          height: 28,
                          decoration: BoxDecoration(
                            color: intToColor(c.colorValue),
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        title: Text(
                          c.name,
                          style: TextStyle(
                            fontWeight: isCurrent
                                ? FontWeight.w700
                                : FontWeight.w500,
                          ),
                        ),
                        subtitle: Text(
                          '第${c.startPeriod}-${c.endPeriod}节'
                          '${c.room.isNotEmpty ? ' · ${c.room}' : ''}'
                          ' · ${c.formattedWeeks}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: isCurrent
                            ? Icon(Icons.check_rounded, size: 18, color: cs.primary)
                            : const Icon(Icons.chevron_right, size: 18),
                        onTap: () => Navigator.pop(ctx, i),
                      );
                    },
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (pickedIdx == null || !mounted) return;
    setState(() => _topIndex = pickedIdx);
    final chosen = widget.group[pickedIdx].course;
    if (widget.onSelectCourse != null) {
      widget.onSelectCourse!(chosen);
    } else if (widget.parentContext.mounted) {
      CourseDetailBottomSheet.show(
        widget.parentContext,
        course: chosen,
        onOpenSubject: widget.onOpenSubject,
      );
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

    // 仅当存在 >= 2 门重叠课程时才挂载横滑切牌识别器，避免单张课程卡片吞掉父级 PageView 横向切周手势！
    return GestureDetector(
      behavior: HitTestBehavior.deferToChild,
      onHorizontalDragEnd: widget.group.length > 1
          ? (details) {
              final velocity = details.primaryVelocity ?? 0;
              if (velocity > 0) {
                setState(
                  () => _topIndex =
                      (_topIndex - 1 + widget.group.length) %
                      widget.group.length,
                );
              } else if (velocity < 0) {
                setState(
                  () => _topIndex = (_topIndex + 1) % widget.group.length,
                );
              }
            }
          : null,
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
                  onStackBadgeTap: isTop && widget.group.length > 1
                      ? () => _showOverlapPicker(context)
                      : null,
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
                        onOpenSubject: widget.onOpenSubject,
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

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';
import '../models/course.dart';
import '../providers/schedule_provider.dart';
import '../providers/workspace_provider.dart';
import '../theme/app_theme.dart';
import '../theme/responsive.dart';
import '../widgets/app_toast.dart';

import 'course_edit_page.dart';
import 'workspace/subject_space_view.dart';

class CourseDetailBottomSheet extends StatefulWidget {
  final Course course;
  final ValueChanged<String>? onOpenSubject;

  const CourseDetailBottomSheet({
    super.key,
    required this.course,
    this.onOpenSubject,
  });

  @override
  State<CourseDetailBottomSheet> createState() =>
      _CourseDetailBottomSheetState();

  static Future<void> show(
    BuildContext context, {
    required Course course,
    ValueChanged<String>? onOpenSubject,
  }) {
    final wide = isDesktopSize(MediaQuery.sizeOf(context));
    if (wide) {
      return showDialog<void>(
        context: context,
        builder: (_) => Dialog(
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: CourseDetailBottomSheet(
              course: course,
              onOpenSubject: onOpenSubject,
            ),
          ),
        ),
      );
    }
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => CourseDetailBottomSheet(
        course: course,
        onOpenSubject: onOpenSubject,
      ),
    );
  }
}

class _CourseDetailBottomSheetState extends State<CourseDetailBottomSheet> {
  bool _submitting = false;

  Course get course => widget.course;

  void _notifyResult(String message, {bool isError = false}) {
    AppToast.show(context, message, isError: isError);
  }

  Future<void> _copy() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    final nav = Navigator.of(context);
    final rootContext = nav.context;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final newCourse = course.copyWith(
      id: const Uuid().v4(),
      name: '${course.name}（副本）',
    );

    try {
      await context.read<ScheduleProvider>().addCourse(newCourse);
      if (!mounted) return;
      nav.pop();
      if (rootContext.mounted) {
        AppToast.show(rootContext, '已复制课程', overlay: overlay);
      }
    } catch (error, stackTrace) {
      debugPrint('Failed to copy course: $error\n$stackTrace');
      if (!mounted) return;
      setState(() => _submitting = false);
      _notifyResult('复制课程失败，请重试', isError: true);
    }
  }

  Future<void> _delete() async {
    if (_submitting) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除课程'),
        content: const Text('确定要删除这门课程吗？'),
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

    if (confirmed != true || !mounted) return;

    setState(() => _submitting = true);
    final nav = Navigator.of(context);
    final rootContext = nav.context;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final provider = context.read<ScheduleProvider>();
    final deletedCourse = course;
    try {
      await provider.deleteCourse(deletedCourse.id);
      if (!mounted) return;
      nav.pop();
      if (rootContext.mounted) {
        AppToast.show(
          rootContext,
          '已删除排课「${deletedCourse.name}」',
          actionLabel: '撤销',
          onAction: () {
            provider.addCourse(deletedCourse).catchError((Object e) {
              debugPrint('Undo delete course failed: $e');
            });
          },
          duration: const Duration(milliseconds: 5000),
          overlay: overlay,
        );
      }
    } catch (error, stackTrace) {
      debugPrint('Failed to delete course: $error\n$stackTrace');
      if (!mounted) return;
      setState(() => _submitting = false);
      _notifyResult('删除课程失败，请重试', isError: true);
    }
  }

  void _edit() {
    if (_submitting) return;
    final nav = Navigator.of(context);
    final rootContext = nav.context;
    nav.pop();
    if (rootContext.mounted) {
      CourseEditBottomSheet.show(rootContext, course: course);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final provider = context.read<ScheduleProvider>();
    final timeSlots = provider.timeSlots;

    // 兼容仅挂载 ScheduleProvider 的独立 Widget 测试，安全读取可选 WorkspaceProvider
    WorkspaceProvider? workspace;
    try {
      workspace = context.watch<WorkspaceProvider>();
    } on ProviderNotFoundException {
      workspace = null;
    }
    final summary =
        workspace?.findSummaryById(course.subjectId) ??
        workspace?.findSummaryByName(course.name);

    final slotsByPeriod = {for (final s in timeSlots) s.period: s};
    final startSlot = slotsByPeriod[course.startPeriod];
    final endSlot = slotsByPeriod[course.endPeriod];
    final timeStr = (startSlot != null && endSlot != null)
        ? ' ${startSlot.startTime}-${endSlot.endTime}'
        : '';

    final wide = isDesktopSize(MediaQuery.sizeOf(context));
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Container(
          padding: EdgeInsets.fromLTRB(
            Gap.xl,
            wide ? Gap.xl : Gap.sm,
            Gap.xl,
            Gap.xl,
          ),
          decoration: BoxDecoration(
            color: wide ? wsColors.cardBg : Colors.transparent,
            borderRadius: wide
                ? BorderRadius.circular(AppRadius.md)
                : null,
          ),
          child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Header with actions
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  course.name,
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                    color: cs.onSurface,
                  ),
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    icon: Icon(Icons.delete_outline, color: cs.error),
                    onPressed: _submitting ? null : _delete,
                    tooltip: '删除',
                  ),
                  IconButton(
                    icon: Icon(Icons.copy_outlined, color: cs.primary),
                    onPressed: _submitting ? null : _copy,
                    tooltip: '复制',
                  ),
                  IconButton(
                    icon: Icon(Icons.edit_outlined, color: cs.primary),
                    onPressed: _submitting ? null : _edit,
                    tooltip: '编辑',
                  ),
                ],
              ),
            ],
          ),
          if (_submitting) ...[
            const SizedBox(height: Gap.sm),
            Semantics(
              liveRegion: true,
              label: '正在处理课程操作',
              child: const LinearProgressIndicator(),
            ),
          ],
          const SizedBox(height: Gap.xl),

          // Details
          _DetailRow(
            icon: Icons.calendar_today_outlined,
            text: course.formattedWeeks,
            color: cs.primary,
          ),
          const SizedBox(height: Gap.md),
          _DetailRow(
            icon: Icons.access_time_outlined,
            text: '第 ${course.startPeriod}-${course.endPeriod} 节$timeStr',
            color: cs.secondary,
          ),
          if (course.teacher.isNotEmpty) ...[
            const SizedBox(height: Gap.md),
            _DetailRow(
              icon: Icons.person_outline,
              text: course.teacher,
              color: cs.tertiary,
            ),
          ],
          if (course.room.isNotEmpty) ...[
            const SizedBox(height: Gap.md),
            _DetailRow(
              icon: Icons.room_outlined,
              text: course.room,
              color: cs.primary,
            ),
          ],
          if (course.note.isNotEmpty) ...[
            const SizedBox(height: Gap.md),
            _DetailRow(
              icon: Icons.notes_outlined,
              text: course.note,
              color: cs.onSurfaceVariant,
            ),
          ],
          if (summary != null) ...[
            const SizedBox(height: Gap.xl),
            Material(
              color: wsColors.cardBg,
              borderRadius: BorderRadius.circular(AppRadius.md),
              child: InkWell(
                borderRadius: BorderRadius.circular(AppRadius.md),
                onTap: _submitting
                    ? null
                    : () {
                        final nav = Navigator.of(context);
                        nav.pop();
                        if (widget.onOpenSubject != null) {
                          widget.onOpenSubject!(summary.subject.id);
                        } else {
                          nav.push(
                            MaterialPageRoute(
                              builder: (_) => SubjectSpacePage(
                                subjectId: summary.subject.id,
                              ),
                            ),
                          );
                        }
                      },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Gap.lg,
                    vertical: Gap.md,
                  ),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    border: Border.all(color: wsColors.subtleBorder),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.auto_stories_outlined,
                        size: 20,
                        color: cs.primary,
                      ),
                      const SizedBox(width: Gap.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              '进入课程专属空间',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              '${summary.pendingTaskCount} 待办 · '
                              '${summary.noteCount} 速记 · '
                              '${summary.quizCount} 题',
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(Icons.arrow_forward_rounded, color: cs.primary),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
        ),
      ),
    );
  }
}

class _DetailRow extends StatelessWidget {
  final IconData icon;
  final String text;
  final Color color;

  const _DetailRow({
    required this.icon,
    required this.text,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(icon, size: 20, color: color),
        ),
        const SizedBox(width: Gap.md),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: 16, color: cs.onSurface),
          ),
        ),
      ],
    );
  }
}

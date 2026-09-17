import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';
import '../models/course.dart';
import '../providers/schedule_provider.dart';
import '../theme/app_theme.dart';

import 'course_edit_page.dart';

class CourseDetailBottomSheet extends StatefulWidget {
  final Course course;

  const CourseDetailBottomSheet({super.key, required this.course});

  @override
  State<CourseDetailBottomSheet> createState() =>
      _CourseDetailBottomSheetState();

  static Future<void> show(BuildContext context, {required Course course}) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => CourseDetailBottomSheet(course: course),
    );
  }
}

class _CourseDetailBottomSheetState extends State<CourseDetailBottomSheet> {
  bool _submitting = false;

  Course get course => widget.course;

  Future<void> _copy() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final newCourse = course.copyWith(
      id: const Uuid().v4(),
      name: '${course.name}（副本）',
    );

    try {
      await context.read<ScheduleProvider>().addCourse(newCourse);
      if (!mounted) return;
      Navigator.of(context).pop();
      messenger?.showSnackBar(const SnackBar(content: Text('已复制课程')));
    } catch (error, stackTrace) {
      debugPrint('Failed to copy course: $error\n$stackTrace');
      if (!mounted) return;
      setState(() => _submitting = false);
      messenger?.showSnackBar(const SnackBar(content: Text('复制课程失败，请重试')));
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
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('删除'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    setState(() => _submitting = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await context.read<ScheduleProvider>().deleteCourse(course.id);
      if (!mounted) return;
      Navigator.of(context).pop();
      messenger?.showSnackBar(const SnackBar(content: Text('已删除课程')));
    } catch (error, stackTrace) {
      debugPrint('Failed to delete course: $error\n$stackTrace');
      if (!mounted) return;
      setState(() => _submitting = false);
      messenger?.showSnackBar(const SnackBar(content: Text('删除课程失败，请重试')));
    }
  }

  void _edit() {
    if (_submitting) return;
    Navigator.of(context).pop();
    CourseEditBottomSheet.show(context, course: course);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final provider = context.read<ScheduleProvider>();
    final timeSlots = provider.timeSlots;

    String timeStr = '';
    if (course.startPeriod >= 1 && course.endPeriod <= timeSlots.length) {
      final start = timeSlots[course.startPeriod - 1].startTime;
      final end = timeSlots[course.endPeriod - 1].endTime;
      timeStr = ' $start-$end';
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(Gap.xl, Gap.xl, Gap.xl, Gap.xxl * 2),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(AppRadius.lg),
        ),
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
        ],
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

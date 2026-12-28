import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../models/course.dart';
import '../models/time_slot.dart';
import '../models/workspace/workspace_models.dart';
import '../providers/schedule_provider.dart';
import '../providers/workspace_provider.dart';
import '../utils/constants.dart';
import '../widgets/app_toast.dart';
import 'user_file_save_service.dart';

/// 标准 RFC 5545 iCalendar (`.ics`) 导出服务：
/// 支持导出当前学期的全部排课（按 `activeWeeks` 精确展开公历日期 + `LOCATION` + `VALARM` 课前提醒）
/// 及 DDL / 考试倒计时，可直接导入 Apple 日历、Google Calendar、Outlook 与各手机系统日历。
class IcsExportService {
  IcsExportService._();

  static const String prodId = '-//SimpleSchedule//V3//CN';

  /// 生成严格符合 RFC 5545（CRLF 换行、75 字节安全折行、文本转义）的 `.ics` 文本。
  static String generateIcs({
    required String calendarName,
    required DateTime semesterStart,
    required List<Course> courses,
    required List<TimeSlot> timeSlots,
    List<TaskEvent> tasks = const [],
    Map<String, String> subjectNamesById = const {},
    bool includeCourses = true,
    bool includeTasks = true,
    bool includeCompletedTasks = false,
    bool includeAlarms = true,
    DateTime? dtStampUtc,
  }) {
    final stamp = (dtStampUtc ?? DateTime.now().toUtc());
    final dtStampStr = _formatUtcDateTime(stamp);
    final week1Monday = normalizeSemesterStart(semesterStart);
    final slotsByPeriod = {for (final s in timeSlots) s.period: s};

    final lines = <String>[
      'BEGIN:VCALENDAR',
      'VERSION:2.0',
      'PRODID:$prodId',
      'CALSCALE:GREGORIAN',
      'METHOD:PUBLISH',
      'X-WR-CALNAME:${escapeText(calendarName.trim().isEmpty ? '简课表' : calendarName.trim())}',
    ];

    if (includeCourses) {
      for (final course in courses) {
        if (course.activeWeeks.isEmpty) continue;
        final startSlot = slotsByPeriod[course.startPeriod];
        final endSlot = slotsByPeriod[course.endPeriod];
        final startHm = _parseHm(startSlot?.startTime) ?? (8, 0);
        final endHm = _parseHm(endSlot?.endTime) ?? _addMinutes(startHm, 90);
        final reminderMinutes = course.reminderMinutesBefore;

        final sortedWeeks = List<int>.from(course.activeWeeks)..sort();
        for (final week in sortedWeeks) {
          if (week < 1 || week > maxAllowedSemesterWeeks) continue;
          final dayOffset = (week - 1) * 7 + (course.day.clamp(1, 7) - 1);
          // IO-03：纯日历加天，免疫夏令时 23/25 小时日偏移
          final eventDate = addCalendarDays(week1Monday, dayOffset);
          final startDt = DateTime(
            eventDate.year,
            eventDate.month,
            eventDate.day,
            startHm.$1,
            startHm.$2,
          );
          var endDt = DateTime(
            eventDate.year,
            eventDate.month,
            eventDate.day,
            endHm.$1,
            endHm.$2,
          );
          if (!endDt.isAfter(startDt)) {
            endDt = startDt.add(const Duration(minutes: 45));
          }

          final descParts = <String>[
            '第 $week 周 · 第 ${course.startPeriod}-${course.endPeriod} 节',
            if (course.teacher.trim().isNotEmpty)
              '教师：${course.teacher.trim()}',
            if (course.note.trim().isNotEmpty) '备注：${course.note.trim()}',
          ];

          lines.add('BEGIN:VEVENT');
          lines.add('UID:course-${_sanitizeUid(course.id)}-w$week@simpleschedule.app');
          lines.add('DTSTAMP:$dtStampStr');
          lines.add('DTSTART:${_formatLocalDateTime(startDt)}');
          lines.add('DTEND:${_formatLocalDateTime(endDt)}');
          lines.add('SUMMARY:${escapeText(course.name)}');
          if (course.room.trim().isNotEmpty) {
            lines.add('LOCATION:${escapeText(course.room.trim())}');
          }
          lines.add('DESCRIPTION:${escapeText(descParts.join('\n'))}');
          lines.add('CATEGORIES:课程');

          if (includeAlarms && reminderMinutes > 0) {
            lines.add('BEGIN:VALARM');
            lines.add('ACTION:DISPLAY');
            lines.add('TRIGGER:-PT${reminderMinutes}M');
            lines.add(
              'DESCRIPTION:${escapeText('还有 $reminderMinutes 分钟上课：${course.name}')}',
            );
            lines.add('END:VALARM');
          }
          lines.add('END:VEVENT');
        }
      }
    }

    if (includeTasks) {
      for (final task in tasks) {
        if (!includeCompletedTasks && task.isDone) continue;
        final isExam = task.kind == TaskEventKind.exam;
        final DateTime startDt;
        final DateTime endDt;
        if (isExam) {
          startDt = task.dueAt;
          endDt = task.dueAt.add(const Duration(hours: 2));
        } else {
          startDt = task.dueAt.subtract(const Duration(minutes: 30));
          endDt = task.dueAt;
        }
        final subjectName = task.subjectId != null
            ? subjectNamesById[task.subjectId!]
            : null;
        final descParts = <String>[
          isExam ? '类型：考试倒计时' : '类型：作业 / DDL',
          if (subjectName != null && subjectName.trim().isNotEmpty)
            '课程：$subjectName',
          if (task.note.trim().isNotEmpty) '说明：${task.note.trim()}',
        ];
        final prefix = isExam ? '[考试] ' : '[DDL] ';

        lines.add('BEGIN:VEVENT');
        lines.add('UID:task-${_sanitizeUid(task.id)}@simpleschedule.app');
        lines.add('DTSTAMP:$dtStampStr');
        lines.add('DTSTART:${_formatLocalDateTime(startDt)}');
        lines.add('DTEND:${_formatLocalDateTime(endDt)}');
        lines.add('SUMMARY:${escapeText('$prefix${task.title}')}');
        if (task.location.trim().isNotEmpty) {
          lines.add('LOCATION:${escapeText(task.location.trim())}');
        }
        lines.add('DESCRIPTION:${escapeText(descParts.join('\n'))}');
        lines.add('CATEGORIES:${isExam ? '考试' : 'DDL'}');

        if (includeAlarms && task.reminderMinutesBefore > 0) {
          lines.add('BEGIN:VALARM');
          lines.add('ACTION:DISPLAY');
          // IO-04：非考试 DDL 的 DTSTART 为截止前 30 分钟、DTEND 为真实截止时间，必须标 RELATED=END 才按截止时刻前 N 分钟响铃
          lines.add(
            isExam
                ? 'TRIGGER:-PT${task.reminderMinutesBefore}M'
                : 'TRIGGER;RELATED=END:-PT${task.reminderMinutesBefore}M',
          );
          lines.add('DESCRIPTION:${escapeText('$prefix${task.title}')}');
          lines.add('END:VALARM');
        }
        lines.add('END:VEVENT');
      }
    }

    lines.add('END:VCALENDAR');

    final folded = lines.map(foldLine).join('\r\n');
    return '$folded\r\n';
  }

  /// 交互式弹窗确认导出范围并保存 `.ics` 文件。
  static Future<bool> exportInteractive(
    BuildContext context, {
    required ScheduleProvider schedule,
    WorkspaceProvider? workspace,
    UserFileSaveService? fileSaver,
  }) async {
    final courses = schedule.courses;
    final pendingTasks = workspace?.pendingTasks ?? const <TaskEvent>[];
    if (courses.isEmpty && pendingTasks.isEmpty) {
      AppToast.show(context, '当前学期暂无可导出的课程或 DDL 日程', isError: true);
      return false;
    }

    var includeCourses = courses.isNotEmpty;
    var includeTasks = pendingTasks.isNotEmpty;
    var includeAlarms = true;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('导出系统日历 (.ics)'),
          content: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '生成标准 RFC 5545 日历文件，可直接导入 Apple 日历、Google Calendar、Outlook 或手机系统日历。',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.5,
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                CheckboxListTile(
                  value: includeCourses,
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text('当前学期全部排课（${courses.length} 条）'),
                  onChanged: courses.isEmpty
                      ? null
                      : (v) => setDialogState(() => includeCourses = v ?? true),
                ),
                CheckboxListTile(
                  value: includeTasks,
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text('未完成 DDL 与考试（${pendingTasks.length} 条）'),
                  onChanged: pendingTasks.isEmpty
                      ? null
                      : (v) => setDialogState(() => includeTasks = v ?? true),
                ),
                CheckboxListTile(
                  value: includeAlarms,
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text('附带课前 / 考前日历提醒 (VALARM)'),
                  onChanged: (v) =>
                      setDialogState(() => includeAlarms = v ?? true),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: (!includeCourses && !includeTasks)
                  ? null
                  : () => Navigator.of(ctx).pop(true),
              child: const Text('导出 .ics'),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true || !context.mounted) return false;

    final semesterName = schedule.activeSet?.name ?? '简课表';
    final subjectNamesById = <String, String>{
      if (workspace != null)
        for (final s in workspace.subjects) s.subject.id: s.subject.name,
    };

    try {
      final ics = generateIcs(
        calendarName: '简课表 · $semesterName',
        semesterStart: schedule.semesterStart,
        courses: courses,
        timeSlots: schedule.timeSlots,
        tasks: pendingTasks,
        subjectNamesById: subjectNamesById,
        includeCourses: includeCourses,
        includeTasks: includeTasks,
        includeAlarms: includeAlarms,
      );

      final safeSem = semesterName
          .replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '_')
          .replaceAll(RegExp(r'_+'), '_');
      final stamp = DateFormat('yyyyMMdd').format(DateTime.now());
      final fileName = '${safeSem.isEmpty ? 'schedule' : safeSem}_$stamp.ics';
      final saver = fileSaver ?? UserFileSaveService.platform();
      final rootOverlay = Overlay.maybeOf(context, rootOverlay: true);
      final savedPath = await saver.saveTextWithPath(
        content: ics,
        fileName: fileName,
        dialogTitle: '导出 iCalendar 日历 (.ics)',
        extension: 'ics',
      );
      if (savedPath != null && context.mounted) {
        final savedLabel = UserFileSaveService.formatSavedPathLabel(
          savedPath,
          fallbackFileName: fileName,
        );
        void showExportToast() {
          if (!context.mounted) return;
          AppToast.show(
            context,
            '已导出日历文件：$savedLabel',
            duration: const Duration(milliseconds: 4000),
            overlay: rootOverlay,
          );
        }

        if (!kIsWeb && Platform.isAndroid) {
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => showExportToast(),
          );
        } else {
          showExportToast();
        }
      }
      return savedPath != null;
    } catch (e) {
      if (context.mounted) {
        AppToast.show(context, '导出 .ics 失败：$e', isError: true);
      }
      return false;
    }
  }

  /// RFC 5545 文本转义（反斜杠、分号、逗号与换行）。
  static String escapeText(String raw) {
    return raw
        .replaceAll('\\', '\\\\')
        .replaceAll(';', '\\;')
        .replaceAll(',', '\\,')
        .replaceAll('\r\n', '\\n')
        .replaceAll('\r', '\\n')
        .replaceAll('\n', '\\n');
  }

  /// RFC 5545 75-octet 行折叠（按 UTF-8 字节计数且绝不截断多字节 Unicode 字符）。
  static String foldLine(String line) {
    final totalBytes = utf8.encode(line).length;
    if (totalBytes <= 75) return line;

    final out = StringBuffer();
    var currentLineBytes = 0;
    var isFirstLine = true;

    for (final rune in line.runes) {
      final char = String.fromCharCode(rune);
      final charBytes = utf8.encode(char).length;
      final limit = isFirstLine ? 75 : 74; // 续行首字符占 1 字节空格
      if (currentLineBytes + charBytes > limit && currentLineBytes > 0) {
        out.write('\r\n ');
        currentLineBytes = 0;
        isFirstLine = false;
      }
      out.write(char);
      currentLineBytes += charBytes;
    }
    return out.toString();
  }

  static String _sanitizeUid(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '');
    return cleaned.isEmpty ? 'item' : cleaned;
  }

  static String _formatLocalDateTime(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final h = dt.hour.toString().padLeft(2, '0');
    final min = dt.minute.toString().padLeft(2, '0');
    final s = dt.second.toString().padLeft(2, '0');
    return '$y$m${d}T$h$min$s';
  }

  static String _formatUtcDateTime(DateTime dt) {
    final u = dt.toUtc();
    return '${_formatLocalDateTime(u)}Z';
  }

  static (int, int)? _parseHm(String? raw) {
    if (raw == null) return null;
    final parts = raw.trim().split(':');
    if (parts.length != 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null || h < 0 || h > 23 || m < 0 || m > 59) {
      return null;
    }
    return (h, m);
  }

  static (int, int) _addMinutes((int, int) hm, int deltaMinutes) {
    final total = (hm.$1 * 60 + hm.$2 + deltaMinutes).clamp(0, 23 * 60 + 59);
    return (total ~/ 60, total % 60);
  }
}

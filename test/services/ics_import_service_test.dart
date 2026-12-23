import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/models/workspace/task_event.dart';
import 'package:simple_schedule/services/ics_export_service.dart';
import 'package:simple_schedule/services/ics_import_service.dart';

void main() {
  final slots = [
    TimeSlot(period: 1, startTime: '08:00', endTime: '08:45'),
    TimeSlot(period: 2, startTime: '08:55', endTime: '09:40'),
    TimeSlot(period: 3, startTime: '10:00', endTime: '10:45'),
    TimeSlot(period: 4, startTime: '10:55', endTime: '11:40'),
    TimeSlot(period: 5, startTime: '14:00', endTime: '14:45'),
    TimeSlot(period: 6, startTime: '14:55', endTime: '15:40'),
  ];
  final semesterStart = DateTime(2026, 9, 7); // Monday (Week 1)

  group('IcsImportService — RFC 5545 unfolding & unescaping', () {
    test('unfolds CRLF/LF continuation lines with space or tab and strips BOM', () {
      const raw =
          '\uFEFFBEGIN:VCALENDAR\r\n'
          'SUMMARY:高等数学与线性代数\r\n 综合强化专题\n\t复习研讨课\r\n'
          'END:VCALENDAR\r\n';
      final lines = IcsImportService.unfoldLines(raw);
      expect(lines, [
        'BEGIN:VCALENDAR',
        'SUMMARY:高等数学与线性代数综合强化专题复习研讨课',
        'END:VCALENDAR',
      ]);
    });

    test('unescapes in a single pass so escaped backslash before n stays literal', () {
      const original = '高数; 微积分, 路径 C:\\notes\\new\n第二行';
      final escaped = IcsExportService.escapeText(original);
      expect(IcsImportService.unescapeText(escaped), original);
    });
  });

  group('IcsImportService — Round-trip with IcsExportService', () {
    test('losslessly round-trips courses, merged activeWeeks, alarms, teacher, notes, DDL and exams', () {
      final mathCourse = Course(
        id: 'course-math-1',
        name: '高等数学, A',
        room: '致远楼; 301',
        teacher: '张教授',
        day: DateTime.tuesday,
        startPeriod: 1,
        duration: 2,
        activeWeeks: const [1, 3, 5, 7],
        colorValue: 0xFFC6613F,
        note: '携带计算器',
        reminderMinutesBefore: 15,
      );
      final peCourse = Course(
        id: 'course-pe',
        name: '大学体育',
        room: '操场',
        day: DateTime.thursday,
        startPeriod: 3,
        duration: 2,
        activeWeeks: const [2, 4],
        colorValue: 0xFF6B8E78,
        reminderMinutesBefore: 0,
      );
      final ddlTask = TaskEvent(
        id: 'task-ddl-1',
        semesterId: 'sem-1',
        subjectId: 'sub-1',
        kind: TaskEventKind.ddl,
        title: '高数第三次作业',
        dueAt: DateTime(2026, 9, 12, 23, 0),
        note: '提交 PDF 至教学平台',
        reminderMinutesBefore: 60,
      );
      final examTask = TaskEvent(
        id: 'task-exam-1',
        semesterId: 'sem-1',
        subjectId: 'sub-1',
        kind: TaskEventKind.exam,
        title: '期中测验',
        dueAt: DateTime(2026, 10, 20, 9, 0),
        location: '教一 202',
        note: '闭卷，带学生证',
        reminderMinutesBefore: 30,
      );

      final ics = IcsExportService.generateIcs(
        calendarName: '2026秋课表',
        semesterStart: semesterStart,
        courses: [mathCourse, peCourse],
        timeSlots: slots,
        tasks: [ddlTask, examTask],
        subjectNamesById: const {'sub-1': '高等数学, A'},
        dtStampUtc: DateTime.utc(2026, 9, 1, 12, 0, 0),
      );

      final result = IcsImportService.parseIcs(
        ics,
        semesterStart: semesterStart,
        timeSlots: slots,
        semesterId: 'sem-imported',
        scheduleSetId: 'set-imported',
      );

      expect(result.calendarName, '2026秋课表');
      expect(result.warnings, isEmpty);
      expect(result.courses, hasLength(2));
      expect(result.tasks, hasLength(2));

      final importedMath = result.courses.firstWhere((c) => c.name == '高等数学, A');
      expect(importedMath.room, '致远楼; 301');
      expect(importedMath.teacher, '张教授');
      expect(importedMath.note, '携带计算器');
      expect(importedMath.day, DateTime.tuesday);
      expect(importedMath.startPeriod, 1);
      expect(importedMath.duration, 2);
      expect(importedMath.activeWeeks, [1, 3, 5, 7]);
      expect(importedMath.reminderMinutesBefore, 15);
      expect(importedMath.scheduleSetId, 'set-imported');

      final importedPe = result.courses.firstWhere((c) => c.name == '大学体育');
      expect(importedPe.room, '操场');
      expect(importedPe.day, DateTime.thursday);
      expect(importedPe.startPeriod, 3);
      expect(importedPe.duration, 2);
      expect(importedPe.activeWeeks, [2, 4]);
      expect(importedPe.reminderMinutesBefore, 0);

      final importedDdl = result.tasks.firstWhere(
        (t) => t.kind == TaskEventKind.ddl,
      );
      expect(importedDdl.title, '高数第三次作业');
      expect(importedDdl.dueAt, DateTime(2026, 9, 12, 23, 0));
      expect(importedDdl.note, '提交 PDF 至教学平台');
      expect(importedDdl.reminderMinutesBefore, 60);
      expect(importedDdl.semesterId, 'sem-imported');

      final importedExam = result.tasks.firstWhere(
        (t) => t.kind == TaskEventKind.exam,
      );
      expect(importedExam.title, '期中测验');
      expect(importedExam.dueAt, DateTime(2026, 10, 20, 9, 0));
      expect(importedExam.location, '教一 202');
      expect(importedExam.note, '闭卷，带学生证');
      expect(importedExam.reminderMinutesBefore, 30);
    });
  });

  group('IcsImportService — RRULE, BYDAY, EXDATE, TZID & period snapping', () {
    test('expands RRULE:FREQ=WEEKLY;INTERVAL=2;COUNT=8 into odd weeks 1..15', () {
      const ics = '''
BEGIN:VCALENDAR
VERSION:2.0
PRODID:-//University//Timetable//EN
X-WR-CALNAME:教务课表
BEGIN:VEVENT
UID:biweekly-lab@uni.edu
DTSTART;TZID="Asia/Shanghai":20260908T140000
DTEND;TZID="Asia/Shanghai":20260908T154000
RRULE:FREQ=WEEKLY;INTERVAL=2;COUNT=8
SUMMARY:操作系统实验
LOCATION:计算机楼 405
DESCRIPTION:Instructor: Dr. Lin\\nNote: 带实验指导书
BEGIN:VALARM
ACTION:DISPLAY
TRIGGER:-PT20M
DESCRIPTION:VALARM 文本不应覆盖课程 DESCRIPTION
END:VALARM
END:VEVENT
END:VCALENDAR
''';

      final result = IcsImportService.parseIcs(
        ics,
        semesterStart: semesterStart,
        timeSlots: slots,
      );

      expect(result.warnings, isEmpty);
      expect(result.courses, hasLength(1));
      final lab = result.courses.single;
      expect(lab.name, '操作系统实验');
      expect(lab.room, '计算机楼 405');
      expect(lab.teacher, 'Dr. Lin');
      expect(lab.note, '带实验指导书');
      expect(lab.day, DateTime.tuesday);
      expect(lab.startPeriod, 5);
      expect(lab.duration, 2);
      expect(lab.activeWeeks, [1, 3, 5, 7, 9, 11, 13, 15]);
      expect(lab.reminderMinutesBefore, 20);
    });

    test('expands BYDAY across multiple weekdays with UNTIL and respects EXDATE', () {
      const ics = '''
BEGIN:VCALENDAR
VERSION:2.0
BEGIN:VEVENT
UID:algo@uni.edu
DTSTART:20260907T100500
DTEND:20260907T113500
RRULE:FREQ=WEEKLY;BYDAY=MO,WE;UNTIL=20260927T235959
EXDATE:20260916T100500
SUMMARY:算法设计与分析
LOCATION:教三 101
DESCRIPTION:授课教师：王教授
END:VEVENT
END:VCALENDAR
''';

      final result = IcsImportService.parseIcs(
        ics,
        semesterStart: semesterStart,
        timeSlots: slots,
      );

      expect(result.warnings, isEmpty);
      // Split into Monday and Wednesday Course entries with same color.
      expect(result.courses, hasLength(2));

      final mon = result.courses.firstWhere((c) => c.day == DateTime.monday);
      final wed = result.courses.firstWhere((c) => c.day == DateTime.wednesday);

      // 10:05-11:35 snaps cleanly to periods 3-4 (10:00-11:40).
      expect(mon.startPeriod, 3);
      expect(mon.duration, 2);
      expect(mon.activeWeeks, [1, 2, 3]);
      expect(mon.teacher, '王教授');

      // 2026-09-16 is Week 2 Wednesday, excluded via EXDATE!
      expect(wed.startPeriod, 3);
      expect(wed.duration, 2);
      expect(wed.activeWeeks, [1, 3]);
      expect(wed.colorValue, mon.colorValue);
      // No VALARM in calendar -> default reminder minutes (15).
      expect(mon.reminderMinutesBefore, 15);
    });

    test('parses VTIMEZONE safely without leaking timezone DTSTART and handles UTF-8 BOM bytes', () {
      const ics = '''
BEGIN:VCALENDAR
VERSION:2.0
BEGIN:VTIMEZONE
TZID:Asia/Shanghai
BEGIN:STANDARD
DTSTART:19700101T000000
TZOFFSETFROM:+0800
TZOFFSETTO:+0800
END:STANDARD
END:VTIMEZONE
BEGIN:VEVENT
DTSTART;TZID=Asia/Shanghai:20260911T080000
DURATION:PT45M
SUMMARY:形势与政策
LOCATION:报告厅
END:VEVENT
END:VCALENDAR
''';
      final bomBytes = [0xEF, 0xBB, 0xBF, ...utf8.encode(ics)];
      final result = IcsImportService.parseBytes(
        bomBytes,
        semesterStart: semesterStart,
        timeSlots: slots,
      );

      expect(result.courses, hasLength(1));
      expect(result.courses.single.name, '形势与政策');
      expect(result.courses.single.day, DateTime.friday);
      expect(result.courses.single.startPeriod, 1);
      expect(result.courses.single.duration, 1);
      expect(result.courses.single.activeWeeks, [1]);
    });

    test('converts UTC Z timestamps to local time, merges RDATE, and warns on unsupported FREQ', () {
      final localStart = DateTime(2026, 9, 10, 14, 0);
      final localEnd = DateTime(2026, 9, 10, 15, 40);
      String fmtUtc(DateTime dt) {
        final u = dt.toUtc();
        return '${u.year.toString().padLeft(4, '0')}'
            '${u.month.toString().padLeft(2, '0')}'
            '${u.day.toString().padLeft(2, '0')}T'
            '${u.hour.toString().padLeft(2, '0')}'
            '${u.minute.toString().padLeft(2, '0')}00Z';
      }

      final rdateLocal = DateTime(2026, 9, 24, 14, 0);
      final ics = '''
BEGIN:VCALENDAR
VERSION:2.0
BEGIN:VEVENT
DTSTART:${fmtUtc(localStart)}
DTEND:${fmtUtc(localEnd)}
RDATE:${fmtUtc(rdateLocal)}
SUMMARY:学术前沿讲座
LOCATION:大礼堂
END:VEVENT
BEGIN:VEVENT
DTSTART:20260908T100000
DTEND:20260908T114000
RRULE:FREQ=MONTHLY;COUNT=2
SUMMARY:月度班会
END:VEVENT
END:VCALENDAR
''';

      final result = IcsImportService.parseIcs(
        ics,
        semesterStart: semesterStart,
        timeSlots: slots,
      );

      final seminar = result.courses.firstWhere((c) => c.name == '学术前沿讲座');
      expect(seminar.day, DateTime.thursday);
      expect(seminar.startPeriod, 5);
      expect(seminar.duration, 2);
      expect(seminar.activeWeeks, [1, 3]);

      final meeting = result.courses.firstWhere((c) => c.name == '月度班会');
      expect(meeting.activeWeeks, [1]);
      expect(result.warnings.join('\n'), contains('MONTHLY'));
    });
  });

  group('IcsImportService — Warnings & error handling', () {
    test('skips out-of-semester, cancelled, all-day non-task, and invalid events with friendly warnings', () {
      const ics = '''
BEGIN:VCALENDAR
VERSION:2.0
BEGIN:VEVENT
DTSTART:20250101T080000
DTEND:20250101T094000
SUMMARY:去年旧课
END:VEVENT
BEGIN:VEVENT
DTSTART;VALUE=DATE:20260925
DTEND;VALUE=DATE:20260926
SUMMARY:中秋节放假
END:VEVENT
BEGIN:VEVENT
DTSTART;VALUE=DATE:20260928
SUMMARY:[DDL] 实验报告截止
END:VEVENT
BEGIN:VEVENT
DTSTART:20260909T080000
DTEND:20260909T094000
STATUS:CANCELLED
SUMMARY:已取消课程
END:VEVENT
BEGIN:VEVENT
DTSTART:BAD_DATE
SUMMARY:坏日期课程
END:VEVENT
BEGIN:VEVENT
DTSTART:20260909T100000
DTEND:20260909T104500
SUMMARY:正常课程
END:VEVENT
END:VCALENDAR
''';

      final result = IcsImportService.parseIcs(
        ics,
        semesterStart: semesterStart,
        timeSlots: slots,
      );

      expect(result.courses, hasLength(1));
      expect(result.courses.single.name, '正常课程');
      // All-day event with [DDL] prefix IS imported as TaskEvent (23:59).
      expect(result.tasks, hasLength(1));
      expect(result.tasks.single.title, '实验报告截止');
      expect(result.tasks.single.dueAt, DateTime(2026, 9, 28, 23, 59));
      expect(result.skippedEventCount, 4);
      expect(result.warnings, isNotEmpty);
      expect(result.warnings.join('\n'), contains('超出当前学期范围'));
      expect(result.warnings.join('\n'), contains('CANCELLED'));
      expect(result.warnings.join('\n'), contains('全天日程'));
      expect(result.warnings.join('\n'), contains('时间格式无法识别'));
    });

    test('throws IcsParseException for empty or non-iCalendar content', () {
      expect(
        () => IcsImportService.parseIcs(
          'not a calendar',
          semesterStart: semesterStart,
          timeSlots: slots,
        ),
        throwsA(isA<IcsParseException>()),
      );
      expect(
        () => IcsImportService.parseIcs(
          '   ',
          semesterStart: semesterStart,
          timeSlots: slots,
        ),
        throwsA(isA<IcsParseException>()),
      );
    });
  });
}

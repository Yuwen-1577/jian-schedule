import 'dart:convert';
import 'dart:io';

import 'package:uuid/uuid.dart';

import '../models/course.dart';
import '../models/time_slot.dart';
import '../models/workspace/task_event.dart';
import '../utils/constants.dart';

/// RFC 5545 iCalendar (`.ics`) 解析异常（消息可直接展示给用户）。
class IcsParseException implements Exception {
  const IcsParseException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 离线 `.ics` 日历导入解析结果。
class IcsImportResult {
  const IcsImportResult({
    this.calendarName,
    required this.courses,
    required this.tasks,
    required this.warnings,
    required this.totalEventCount,
    required this.skippedEventCount,
  });

  final String? calendarName;
  final List<Course> courses;
  final List<TaskEvent> tasks;
  final List<String> warnings;
  final int totalEventCount;
  final int skippedEventCount;

  bool get isEmpty => courses.isEmpty && tasks.isEmpty;
}

/// 纯 Dart、零外部依赖的 RFC 5545 iCalendar (`.ics`) 离线导入服务。
///
/// 完整兼容：
/// - 本应用 `IcsExportService` 导出的排课与 DDL / 考试 `.ics`（无损往返）；
/// - 常见高校教务系统、Apple 日历、Google Calendar、Outlook、WakeUp 导出的 `.ics` 文件；
/// - RFC 5545 行折行（CRLF/LF + 空格/制表符）、文本转义（`\\` / `\,` / `\;` / `\n`）、
///   `RRULE`（`FREQ=WEEKLY` / `DAILY`、`INTERVAL`、`COUNT`、`UNTIL`、`BYDAY`、`WKST`）、
///   `EXDATE`、`RDATE` 与 `VALARM` 提前提醒。
class IcsImportService {
  IcsImportService._();

  static const int maxFileBytes = 10 * 1024 * 1024;
  static const int maxEvents = 5000;
  static const int maxOccurrencesPerEvent = 128;
  static const int defaultCourseReminderMinutes = 15;
  static const int defaultTaskReminderMinutes = 60;

  static final RegExp _foldPattern = RegExp(r'\n[ \t]');
  static final RegExp _dateOnlyPattern = RegExp(r'^(\d{4})(\d{2})(\d{2})$');
  static final RegExp _dateTimePattern = RegExp(
    r'^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})?(Z)?$',
    caseSensitive: false,
  );
  static final RegExp _durationPattern = RegExp(
    r'^([+-])?P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$',
    caseSensitive: false,
  );
  static final RegExp _teacherLinePattern = RegExp(
    r'^(?:授课教师|任课教师|教师|老师|主讲|teacher|instructor)\s*[:：]\s*(.+)$',
    caseSensitive: false,
  );
  static final RegExp _noteLinePattern = RegExp(
    r'^(?:备注|说明|note)\s*[:：]\s*(.+)$',
    caseSensitive: false,
  );
  static final RegExp _generatedWeekLinePattern = RegExp(
    r'^第\s*\d+\s*周\s*[·•\-]\s*第\s*\d+(?:\s*-\s*\d+)?\s*节$',
  );
  static final RegExp _taskExamPrefixPattern = RegExp(
    r'^(?:\[考试\]|【考试】|\[exam\])\s*',
    caseSensitive: false,
  );
  static final RegExp _taskDdlPrefixPattern = RegExp(
    r'^(?:\[ddl\]|【ddl】|\[作业\]|【作业】|\[deadline\])\s*',
    caseSensitive: false,
  );
  static final RegExp _taskMetaLinePattern = RegExp(
    r'^(?:类型|课程)\s*[:：]\s*.+$',
  );

  static const Map<String, int> _byDayMap = {
    'MO': DateTime.monday,
    'TU': DateTime.tuesday,
    'WE': DateTime.wednesday,
    'TH': DateTime.thursday,
    'FR': DateTime.friday,
    'SA': DateTime.saturday,
    'SU': DateTime.sunday,
  };

  /// 从本地 `.ics` 文件读取并解析为课表课程与 DDL/考试任务。
  static Future<IcsImportResult> parseFile(
    String filePath, {
    required DateTime semesterStart,
    required List<TimeSlot> timeSlots,
    String semesterId = '',
    String scheduleSetId = '',
    int maxWeeks = maxWeekCount,
    int defaultReminderMinutes = defaultCourseReminderMinutes,
    int defaultTaskReminderMinutes = IcsImportService.defaultTaskReminderMinutes,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw const IcsParseException('找不到所选 .ics 日历文件');
    }
    final length = await file.length();
    if (length == 0) {
      throw const IcsParseException('.ics 文件为空');
    }
    if (length > maxFileBytes) {
      throw const IcsParseException('.ics 文件过大，最大支持 10 MB');
    }
    final bytes = await file.readAsBytes();
    return parseBytes(
      bytes,
      semesterStart: semesterStart,
      timeSlots: timeSlots,
      semesterId: semesterId,
      scheduleSetId: scheduleSetId,
      maxWeeks: maxWeeks,
      defaultReminderMinutes: defaultReminderMinutes,
      defaultTaskReminderMinutes: defaultTaskReminderMinutes,
    );
  }

  /// 从 UTF-8 字节数组（自动去除 BOM）解析 `.ics` 日历。
  static IcsImportResult parseBytes(
    List<int> bytes, {
    required DateTime semesterStart,
    required List<TimeSlot> timeSlots,
    String semesterId = '',
    String scheduleSetId = '',
    int maxWeeks = maxWeekCount,
    int defaultReminderMinutes = defaultCourseReminderMinutes,
    int defaultTaskReminderMinutes = IcsImportService.defaultTaskReminderMinutes,
  }) {
    if (bytes.isEmpty) {
      throw const IcsParseException('.ics 文件为空');
    }
    if (bytes.length > maxFileBytes) {
      throw const IcsParseException('.ics 文件过大，最大支持 10 MB');
    }
    var data = bytes;
    if (data.length >= 3 &&
        data[0] == 0xEF &&
        data[1] == 0xBB &&
        data[2] == 0xBF) {
      data = data.sublist(3);
    }
    final String text;
    try {
      text = utf8.decode(data, allowMalformed: false);
    } on FormatException catch (e) {
      throw IcsParseException('.ics 文件不是有效的 UTF-8 文本：${e.message}');
    }
    return parseIcs(
      text,
      semesterStart: semesterStart,
      timeSlots: timeSlots,
      semesterId: semesterId,
      scheduleSetId: scheduleSetId,
      maxWeeks: maxWeeks,
      defaultReminderMinutes: defaultReminderMinutes,
      defaultTaskReminderMinutes: defaultTaskReminderMinutes,
    );
  }

  /// 解析 RFC 5545 `.ics` 文本为 [Course] 与 [TaskEvent] 列表。
  static IcsImportResult parseIcs(
    String icsContent, {
    required DateTime semesterStart,
    required List<TimeSlot> timeSlots,
    String semesterId = '',
    String scheduleSetId = '',
    int maxWeeks = maxWeekCount,
    int defaultReminderMinutes = defaultCourseReminderMinutes,
    int defaultTaskReminderMinutes = IcsImportService.defaultTaskReminderMinutes,
  }) {
    if (icsContent.trim().isEmpty) {
      throw const IcsParseException('.ics 文件内容为空');
    }
    if (icsContent.length > maxFileBytes) {
      throw const IcsParseException('.ics 文件内容过大，最大支持 10 MB');
    }

    final lines = unfoldLines(icsContent);
    final warnings = <String>[];
    final effectiveMaxWeeks = maxWeeks.clamp(1, maxAllowedSemesterWeeks);
    final week1Monday = normalizeSemesterStart(semesterStart);
    final resolvedSlots = _prepareTimeSlots(timeSlots);

    var hasCalendar = false;
    var warnedEventLimit = false;
    String? calendarName;
    final rawEvents = <_RawVEvent>[];
    final componentStack = <String>[];
    _RawVEvent? currentEvent;
    _RawVAlarm? currentAlarm;

    for (final line in lines) {
      final prop = _parseContentLine(line);
      if (prop == null) continue;

      if (prop.name == 'BEGIN') {
        final comp = prop.value.trim().toUpperCase();
        if (comp == 'VCALENDAR') {
          hasCalendar = true;
        } else if (comp == 'VEVENT') {
          if (rawEvents.length >= maxEvents) {
            // IO-04：超出上限仅记录一次汇总告警，不逐条刷屏
            if (!warnedEventLimit) {
              warnings.add('日历事件数量超过上限 $maxEvents，超出部分已忽略');
              warnedEventLimit = true;
            }
            componentStack.add('SKIP_VEVENT');
            continue;
          }
          currentEvent = _RawVEvent();
        } else if (comp == 'VALARM' && currentEvent != null) {
          currentAlarm = _RawVAlarm();
        }
        componentStack.add(comp);
        continue;
      }

      if (prop.name == 'END') {
        final comp = prop.value.trim().toUpperCase();
        if (componentStack.isNotEmpty) {
          // IO-04：兼容未闭合 VALARM 直接遇到 END:VEVENT 的异常日历，按目标组件安全回退栈而不静默丢弃整条 VEVENT
          if (comp == 'VEVENT' &&
              componentStack.contains('VEVENT') &&
              componentStack.last != 'VEVENT') {
            while (componentStack.isNotEmpty && componentStack.last != 'VEVENT') {
              final stray = componentStack.removeLast();
              if (stray == 'VALARM' &&
                  currentEvent != null &&
                  currentAlarm != null) {
                currentEvent.alarms.add(currentAlarm);
                currentAlarm = null;
              }
            }
          }
          final popped = componentStack.removeLast();
          if (popped == 'VALARM' && currentEvent != null && currentAlarm != null) {
            currentEvent.alarms.add(currentAlarm);
            currentAlarm = null;
          } else if ((popped == 'VEVENT' || comp == 'VEVENT') &&
              currentEvent != null) {
            rawEvents.add(currentEvent);
            currentEvent = null;
            currentAlarm = null;
          }
        }
        continue;
      }

      if (componentStack.isEmpty) continue;
      final activeComponent = componentStack.last;

      if (activeComponent == 'VCALENDAR') {
        if ((prop.name == 'X-WR-CALNAME' || prop.name == 'NAME') &&
            (calendarName == null || calendarName.isEmpty)) {
          final parsedName = unescapeText(prop.value).trim();
          if (parsedName.isNotEmpty) {
            calendarName = parsedName;
          }
        }
        continue;
      }

      if (activeComponent == 'VALARM' && currentAlarm != null) {
        if (prop.name == 'TRIGGER') {
          currentAlarm.triggerRaw = prop.value.trim();
          currentAlarm.triggerParams = prop.params;
        }
        continue;
      }

      if (activeComponent == 'VEVENT' && currentEvent != null) {
        switch (prop.name) {
          case 'UID':
            currentEvent.uid = prop.value.trim();
          case 'SUMMARY':
            currentEvent.summary = unescapeText(prop.value).trim();
          case 'LOCATION':
            currentEvent.location = unescapeText(prop.value).trim();
          case 'DESCRIPTION':
            currentEvent.description = unescapeText(prop.value);
          case 'DTSTART':
            currentEvent.dtStartRaw = prop.value.trim();
            currentEvent.dtStartParams = prop.params;
          case 'DTEND':
            currentEvent.dtEndRaw = prop.value.trim();
            currentEvent.dtEndParams = prop.params;
          case 'DURATION':
            currentEvent.durationRaw = prop.value.trim();
          case 'RRULE':
            currentEvent.rruleRaw = prop.value.trim();
          case 'EXDATE':
            currentEvent.exDates.add(
              _RawDateList(prop.value.trim(), prop.params),
            );
          case 'RDATE':
            currentEvent.rDates.add(
              _RawDateList(prop.value.trim(), prop.params),
            );
          case 'CATEGORIES':
            for (final token in _splitUnescapedCommas(prop.value)) {
              final cleaned = unescapeText(token).trim();
              if (cleaned.isNotEmpty) {
                currentEvent.categories.add(cleaned);
              }
            }
          case 'STATUS':
            currentEvent.status = prop.value.trim().toUpperCase();
        }
      }
    }

    if (!hasCalendar) {
      throw const IcsParseException('文件内容不是有效的 .ics 日历格式（缺少 BEGIN:VCALENDAR）');
    }

    final hasAnyValarm = rawEvents.any((e) => e.alarms.isNotEmpty);
    final courseGroups = <_CourseGroupKey, _CourseAccumulator>{};
    final tasks = <TaskEvent>[];
    const uuid = Uuid();

    var skippedEvents = 0;
    var cancelledEvents = 0;
    var missingFieldsEvents = 0;
    var unparseableDateEvents = 0;
    var allDayCourseEvents = 0;
    var outOfSemesterOccurrences = 0;
    var snappedFarCount = 0;
    final unsupportedFreqs = <String>{};

    for (final ev in rawEvents) {
      if (ev.status == 'CANCELLED') {
        cancelledEvents++;
        skippedEvents++;
        continue;
      }

      if (ev.summary.isEmpty || ev.dtStartRaw == null) {
        missingFieldsEvents++;
        skippedEvents++;
        continue;
      }

      final parsedStart = _parseIcsDateTime(ev.dtStartRaw!, ev.dtStartParams);
      if (parsedStart == null) {
        unparseableDateEvents++;
        skippedEvents++;
        continue;
      }

      _ParsedIcsDateTime? parsedEnd;
      if (ev.dtEndRaw != null) {
        parsedEnd = _parseIcsDateTime(ev.dtEndRaw!, ev.dtEndParams);
      }

      final Duration eventDuration;
      final bool hasExplicitEnd;
      if (parsedEnd != null && parsedEnd.dateTime.isAfter(parsedStart.dateTime)) {
        eventDuration = parsedEnd.dateTime.difference(parsedStart.dateTime);
        hasExplicitEnd = true;
      } else if (ev.durationRaw != null) {
        final d = _parseIcsDuration(ev.durationRaw!);
        if (d != null && !d.isNegative && d > Duration.zero) {
          eventDuration = d;
          hasExplicitEnd = true;
        } else {
          eventDuration = const Duration(minutes: 45);
          hasExplicitEnd = false;
        }
      } else {
        eventDuration = parsedStart.isAllDay
            ? const Duration(days: 1)
            : const Duration(minutes: 45);
        hasExplicitEnd = false;
      }

      final alarmMinutes = _extractAlarmMinutes(ev.alarms, parsedStart.dateTime);
      final taskKind = _detectTaskKind(ev);

      final expansion = _expandOccurrences(
        event: ev,
        start: parsedStart,
        week1Monday: week1Monday,
        effectiveMaxWeeks: effectiveMaxWeeks,
      );
      if (expansion.unsupportedFreq != null) {
        unsupportedFreqs.add(expansion.unsupportedFreq!);
      }

      if (expansion.starts.isEmpty) {
        skippedEvents++;
        continue;
      }

      if (taskKind != null) {
        final cleanTitle = _stripTaskPrefix(ev.summary);
        final note = _extractTaskNote(ev.description);
        final reminder =
            alarmMinutes ?? (hasAnyValarm ? 0 : defaultTaskReminderMinutes);

        for (final occStart in expansion.starts) {
          final occEnd = occStart.add(eventDuration);
          final DateTime dueAt;
          if (taskKind == TaskEventKind.exam) {
            dueAt = occStart;
          } else if (parsedStart.isAllDay) {
            dueAt = DateTime(
              occStart.year,
              occStart.month,
              occStart.day,
              23,
              59,
            );
          } else if (hasExplicitEnd && occEnd.isAfter(occStart)) {
            dueAt = occEnd;
          } else {
            dueAt = occStart;
          }

          tasks.add(
            TaskEvent(
              id: uuid.v4(),
              semesterId: semesterId,
              kind: taskKind,
              title: cleanTitle.isEmpty ? ev.summary : cleanTitle,
              dueAt: dueAt,
              location: ev.location,
              note: note,
              reminderMinutesBefore: reminder,
            ),
          );
        }
        continue;
      }

      if (parsedStart.isAllDay) {
        allDayCourseEvents++;
        skippedEvents++;
        continue;
      }

      final parsedDesc = _extractCourseDescription(ev.description);
      final reminder =
          alarmMinutes ?? (hasAnyValarm ? 0 : defaultReminderMinutes);
      var importedAtLeastOne = false;

      for (final occStart in expansion.starts) {
        final week = calculateTeachingWeekOrNull(week1Monday, occStart);
        if (week == null || week > effectiveMaxWeeks) {
          outOfSemesterOccurrences++;
          continue;
        }

        final occEnd = occStart.add(eventDuration);
        final snapped = _snapToPeriods(occStart, occEnd, resolvedSlots);
        if (snapped.startDeltaMinutes > 60) {
          snappedFarCount++;
        }

        final key = _CourseGroupKey(
          name: ev.summary,
          day: occStart.weekday,
          startPeriod: snapped.startPeriod,
          duration: snapped.duration,
          room: ev.location,
        );

        final acc = courseGroups.putIfAbsent(
          key,
          () => _CourseAccumulator(
            key: key,
            teacher: parsedDesc.teacher,
            note: parsedDesc.note,
            reminderMinutesBefore: reminder,
          ),
        );
        acc.weeks.add(week);
        if (acc.teacher.isEmpty && parsedDesc.teacher.isNotEmpty) {
          acc.teacher = parsedDesc.teacher;
        }
        if (acc.note.isEmpty && parsedDesc.note.isNotEmpty) {
          acc.note = parsedDesc.note;
        }
        if (acc.reminderMinutesBefore == 0 && reminder > 0) {
          acc.reminderMinutesBefore = reminder;
        }
        importedAtLeastOne = true;
      }

      if (!importedAtLeastOne) {
        skippedEvents++;
      }
    }

    final courses = courseGroups.values.map((acc) {
      final sortedWeeks = acc.weeks.toList()..sort();
      final colorValue =
          presetColors[stableId(acc.key.name) % presetColors.length];
      return Course(
        id: uuid.v4(),
        name: acc.key.name,
        room: acc.key.room,
        teacher: acc.teacher,
        day: acc.key.day,
        startPeriod: acc.key.startPeriod,
        duration: acc.key.duration,
        activeWeeks: sortedWeeks,
        colorValue: colorValue,
        note: acc.note,
        scheduleSetId: scheduleSetId,
        reminderMinutesBefore: acc.reminderMinutesBefore,
      );
    }).toList()
      ..sort((a, b) {
        final byDay = a.day.compareTo(b.day);
        if (byDay != 0) return byDay;
        final byPeriod = a.startPeriod.compareTo(b.startPeriod);
        if (byPeriod != 0) return byPeriod;
        return a.name.compareTo(b.name);
      });

    tasks.sort((a, b) {
      final byDue = a.dueAt.compareTo(b.dueAt);
      return byDue != 0 ? byDue : a.title.compareTo(b.title);
    });

    if (cancelledEvents > 0) {
      warnings.add('已跳过 $cancelledEvents 条已取消（CANCELLED）的日历事件');
    }
    if (missingFieldsEvents > 0) {
      warnings.add('已跳过 $missingFieldsEvents 条缺少标题或开始时间的事件');
    }
    if (unparseableDateEvents > 0) {
      warnings.add('已跳过 $unparseableDateEvents 条时间格式无法识别的事件');
    }
    if (allDayCourseEvents > 0) {
      warnings.add('已跳过 $allDayCourseEvents 条全天日程（未标注 DDL / 考试，无法映射到节次）');
    }
    if (outOfSemesterOccurrences > 0) {
      warnings.add(
        '已跳过 $outOfSemesterOccurrences 次超出当前学期范围（第 1-$effectiveMaxWeeks 周）的排课，请核对开学日期',
      );
    }
    if (snappedFarCount > 0) {
      warnings.add('$snappedFarCount 次排课时间与作息表偏差超过 60 分钟，已吸附至最接近节次');
    }
    if (unsupportedFreqs.isNotEmpty) {
      warnings.add(
        '部分事件使用了暂不支持展开的重复规则（${unsupportedFreqs.join(' / ')}），已保留首条日程',
      );
    }

    return IcsImportResult(
      calendarName: calendarName,
      courses: courses,
      tasks: tasks,
      warnings: warnings,
      totalEventCount: rawEvents.length,
      skippedEventCount: skippedEvents,
    );
  }

  /// RFC 5545 §3.1 行展开：合并以单个空格或制表符开头的续行。
  static List<String> unfoldLines(String raw) {
    var normalized = raw;
    if (normalized.startsWith('\uFEFF')) {
      normalized = normalized.substring(1);
    }
    normalized = normalized.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final unfolded = normalized.replaceAll(_foldPattern, '');
    return unfolded
        .split('\n')
        .where((line) => line.trim().isNotEmpty)
        .toList(growable: false);
  }

  /// RFC 5545 §3.3.11 单遍文本反转义（`\\` / `\,` / `\;` / `\n` / `\N`）。
  static String unescapeText(String raw) {
    if (!raw.contains('\\')) return raw;
    final out = StringBuffer();
    for (var i = 0; i < raw.length; i++) {
      final ch = raw[i];
      if (ch == '\\' && i + 1 < raw.length) {
        final next = raw[i + 1];
        switch (next) {
          case '\\':
            out.write('\\');
            i++;
          case ',':
            out.write(',');
            i++;
          case ';':
            out.write(';');
            i++;
          case 'n':
          case 'N':
            out.write('\n');
            i++;
          default:
            out.write(ch);
        }
      } else {
        out.write(ch);
      }
    }
    return out.toString();
  }

  static _ContentLine? _parseContentLine(String line) {
    var inQuotes = false;
    var colonIndex = -1;
    for (var i = 0; i < line.length; i++) {
      final ch = line[i];
      if (ch == '"') {
        inQuotes = !inQuotes;
      } else if (ch == ':' && !inQuotes) {
        colonIndex = i;
        break;
      }
    }
    if (colonIndex <= 0) return null;

    final left = line.substring(0, colonIndex);
    final value = line.substring(colonIndex + 1);
    final parts = _splitOutsideQuotes(left, ';');
    if (parts.isEmpty) return null;

    final name = parts.first.trim().toUpperCase();
    if (name.isEmpty) return null;

    final params = <String, String>{};
    for (var i = 1; i < parts.length; i++) {
      final seg = parts[i];
      final eq = seg.indexOf('=');
      if (eq <= 0) continue;
      final key = seg.substring(0, eq).trim().toUpperCase();
      var val = seg.substring(eq + 1).trim();
      if (val.length >= 2 && val.startsWith('"') && val.endsWith('"')) {
        val = val.substring(1, val.length - 1);
      }
      params[key] = val;
    }

    return _ContentLine(name: name, params: params, value: value);
  }

  static List<String> _splitOutsideQuotes(String input, String delimiter) {
    final result = <String>[];
    final current = StringBuffer();
    var inQuotes = false;
    for (var i = 0; i < input.length; i++) {
      final ch = input[i];
      if (ch == '"') {
        inQuotes = !inQuotes;
        current.write(ch);
      } else if (ch == delimiter && !inQuotes) {
        result.add(current.toString());
        current.clear();
      } else {
        current.write(ch);
      }
    }
    result.add(current.toString());
    return result;
  }

  static List<String> _splitUnescapedCommas(String input) {
    final result = <String>[];
    final current = StringBuffer();
    var escaped = false;
    for (var i = 0; i < input.length; i++) {
      final ch = input[i];
      if (escaped) {
        current.write(ch);
        escaped = false;
      } else if (ch == '\\') {
        current.write(ch);
        escaped = true;
      } else if (ch == ',') {
        result.add(current.toString());
        current.clear();
      } else {
        current.write(ch);
      }
    }
    result.add(current.toString());
    return result;
  }

  static _ParsedIcsDateTime? _parseIcsDateTime(
    String raw,
    Map<String, String> params,
  ) {
    final cleaned = raw.trim();
    final valueParam = params['VALUE']?.toUpperCase();

    final dateMatch = _dateOnlyPattern.firstMatch(cleaned);
    if (dateMatch != null) {
      final y = int.parse(dateMatch.group(1)!);
      final m = int.parse(dateMatch.group(2)!);
      final d = int.parse(dateMatch.group(3)!);
      final dt = _safeLocalDateTime(y, m, d, 0, 0, 0);
      if (dt == null) return null;
      return _ParsedIcsDateTime(dt, isAllDay: true);
    }

    final dtMatch = _dateTimePattern.firstMatch(cleaned);
    if (dtMatch == null) return null;

    final y = int.parse(dtMatch.group(1)!);
    final m = int.parse(dtMatch.group(2)!);
    final d = int.parse(dtMatch.group(3)!);
    final hh = int.parse(dtMatch.group(4)!);
    final mm = int.parse(dtMatch.group(5)!);
    final ss = dtMatch.group(6) != null ? int.parse(dtMatch.group(6)!) : 0;
    final isUtcSuffix = dtMatch.group(7) != null;
    final tzidRaw = params['TZID']?.trim();
    final tzid = tzidRaw?.toUpperCase();
    final isUtcTzid =
        tzid == 'UTC' || tzid == 'ETC/UTC' || tzid == 'GMT' || tzid == 'ETC/GMT';

    if (isUtcSuffix || isUtcTzid) {
      final utc = _safeUtcDateTime(y, m, d, hh, mm, ss);
      if (utc == null) return null;
      return _ParsedIcsDateTime(
        utc.toLocal(),
        isAllDay: valueParam == 'DATE',
      );
    }

    // IO-04：支持常见 IANA / Windows TZID 与固定 UTC±HH:MM 偏移换算至本机时区
    if (tzid != null && tzid.isNotEmpty) {
      final fixedOffset = _resolveCommonTzOffset(tzid);
      if (fixedOffset != null) {
        final wallUtc = _safeUtcDateTime(y, m, d, hh, mm, ss);
        if (wallUtc != null) {
          final realUtc = wallUtc.subtract(fixedOffset);
          return _ParsedIcsDateTime(
            realUtc.toLocal(),
            isAllDay: valueParam == 'DATE',
          );
        }
      }
    }

    final local = _safeLocalDateTime(y, m, d, hh, mm, ss);
    if (local == null) return null;
    return _ParsedIcsDateTime(local, isAllDay: valueParam == 'DATE');
  }

  static Duration? _resolveCommonTzOffset(String upperTzid) {
    const fixedOffsetsMinutes = <String, int>{
      'ASIA/SHANGHAI': 480,
      'ASIA/CHONGQING': 480,
      'ASIA/HARBIN': 480,
      'ASIA/HONG_KONG': 480,
      'ASIA/TAIPEI': 480,
      'ASIA/SINGAPORE': 480,
      'CHINA STANDARD TIME': 480,
      'ASIA/TOKYO': 540,
      'TOKYO STANDARD TIME': 540,
      'ASIA/SEOUL': 540,
      'KOREA STANDARD TIME': 540,
    };
    final mapped = fixedOffsetsMinutes[upperTzid];
    if (mapped != null) return Duration(minutes: mapped);
    final offsetMatch = RegExp(
      r'^(?:UTC|GMT)([+-])(\d{1,2})(?::?(\d{2}))?$',
    ).firstMatch(upperTzid);
    if (offsetMatch != null) {
      final sign = offsetMatch.group(1) == '-' ? -1 : 1;
      final h = int.tryParse(offsetMatch.group(2)!) ?? 0;
      final m = int.tryParse(offsetMatch.group(3) ?? '0') ?? 0;
      if (h <= 14 && m < 60) {
        return Duration(minutes: sign * (h * 60 + m));
      }
    }
    return null;
  }

  static DateTime? _safeLocalDateTime(
    int y,
    int m,
    int d,
    int hh,
    int mm,
    int ss,
  ) {
    if (m < 1 || m > 12 || d < 1 || d > 31) return null;
    if (hh < 0 || hh > 23 || mm < 0 || mm > 59 || ss < 0 || ss > 59) {
      return null;
    }
    final dt = DateTime(y, m, d, hh, mm, ss);
    if (dt.year != y || dt.month != m || dt.day != d) return null;
    return dt;
  }

  static DateTime? _safeUtcDateTime(
    int y,
    int m,
    int d,
    int hh,
    int mm,
    int ss,
  ) {
    if (m < 1 || m > 12 || d < 1 || d > 31) return null;
    if (hh < 0 || hh > 23 || mm < 0 || mm > 59 || ss < 0 || ss > 59) {
      return null;
    }
    final dt = DateTime.utc(y, m, d, hh, mm, ss);
    if (dt.year != y || dt.month != m || dt.day != d) return null;
    return dt;
  }

  static Duration? _parseIcsDuration(String raw) {
    final m = _durationPattern.firstMatch(raw.trim());
    if (m == null) return null;
    final hasAny =
        m.group(2) != null ||
        m.group(3) != null ||
        m.group(4) != null ||
        m.group(5) != null ||
        m.group(6) != null;
    if (!hasAny) return null;

    final sign = m.group(1) == '-' ? -1 : 1;
    final weeks = int.tryParse(m.group(2) ?? '') ?? 0;
    final days = int.tryParse(m.group(3) ?? '') ?? 0;
    final hours = int.tryParse(m.group(4) ?? '') ?? 0;
    final minutes = int.tryParse(m.group(5) ?? '') ?? 0;
    final seconds = int.tryParse(m.group(6) ?? '') ?? 0;

    final totalSeconds =
        weeks * 7 * 86400 +
        days * 86400 +
        hours * 3600 +
        minutes * 60 +
        seconds;
    return Duration(seconds: sign * totalSeconds);
  }

  static int? _extractAlarmMinutes(
    List<_RawVAlarm> alarms,
    DateTime eventStart,
  ) {
    for (final alarm in alarms) {
      final raw = alarm.triggerRaw;
      if (raw == null || raw.isEmpty) continue;
      final valueType = alarm.triggerParams['VALUE']?.toUpperCase();
      if (valueType == 'DATE-TIME') {
        final dt = _parseIcsDateTime(raw, alarm.triggerParams);
        if (dt != null) {
          final diffMin = eventStart.difference(dt.dateTime).inMinutes;
          if (diffMin > 0) return diffMin;
        }
        continue;
      }
      final duration = _parseIcsDuration(raw);
      if (duration != null && duration.isNegative) {
        final mins = (-duration.inSeconds / 60).round();
        if (mins > 0) return mins;
      }
    }
    return null;
  }

  static _OccurrenceExpansion _expandOccurrences({
    required _RawVEvent event,
    required _ParsedIcsDateTime start,
    required DateTime week1Monday,
    required int effectiveMaxWeeks,
  }) {
    final generated = <DateTime>[];
    String? unsupportedFreq;

    if (event.rruleRaw == null || event.rruleRaw!.isEmpty) {
      generated.add(start.dateTime);
    } else {
      final parts = <String, String>{};
      for (final seg in event.rruleRaw!.split(';')) {
        final eq = seg.indexOf('=');
        if (eq <= 0) continue;
        parts[seg.substring(0, eq).trim().toUpperCase()] =
            seg.substring(eq + 1).trim().toUpperCase();
      }

      final freq = parts['FREQ'];
      final interval = (int.tryParse(parts['INTERVAL'] ?? '') ?? 1).clamp(
        1,
        52,
      );
      final count = parts['COUNT'] != null ? int.tryParse(parts['COUNT']!) : null;
      DateTime? untilEnd;
      if (parts['UNTIL'] != null) {
        final parsedUntil = _parseIcsDateTime(parts['UNTIL']!, const {});
        if (parsedUntil != null) {
          untilEnd = parsedUntil.isAllDay
              ? DateTime(
                  parsedUntil.dateTime.year,
                  parsedUntil.dateTime.month,
                  parsedUntil.dateTime.day,
                  23,
                  59,
                  59,
                )
              : parsedUntil.dateTime;
        }
      }

      final semesterEndExclusive = DateTime(
        week1Monday.year,
        week1Monday.month,
        week1Monday.day + effectiveMaxWeeks * 7,
      );
      final occurrenceCap = count != null
          ? count.clamp(0, maxOccurrencesPerEvent)
          : maxOccurrencesPerEvent;

      if (count != null && count <= 0) {
        return const _OccurrenceExpansion(starts: []);
      }

      if (freq == 'WEEKLY') {
        final wkst = _byDayMap[parts['WKST']] ?? DateTime.monday;
        final byDays = <int>{};
        final rawByDay = parts['BYDAY'];
        if (rawByDay != null && rawByDay.isNotEmpty) {
          for (final token in rawByDay.split(',')) {
            final cleaned = token.trim().replaceAll(RegExp(r'^[+-]?\d+'), '');
            final wd = _byDayMap[cleaned];
            if (wd != null) byDays.add(wd);
          }
        }
        if (byDays.isEmpty) {
          byDays.add(start.dateTime.weekday);
        }

        final sortedOffsets =
            byDays.map((wd) => (wd - wkst + 7) % 7).toList()..sort();

        final startDateOnly = DateTime(
          start.dateTime.year,
          start.dateTime.month,
          start.dateTime.day,
        );
        final daysSinceWkst = (startDateOnly.weekday - wkst + 7) % 7;
        final firstWeekAnchor = DateTime(
          startDateOnly.year,
          startDateOnly.month,
          startDateOnly.day - daysSinceWkst,
        );

        // RFC 5545 §3.8.5.3: DTSTART 始终作为首个实例（即使未在 BYDAY 中列出）。
        if (!byDays.contains(start.dateTime.weekday)) {
          generated.add(start.dateTime);
        }

        var done = generated.length >= occurrenceCap;
        for (var weekStep = 0; !done && weekStep <= 260; weekStep++) {
          final weekAnchor = DateTime(
            firstWeekAnchor.year,
            firstWeekAnchor.month,
            firstWeekAnchor.day + weekStep * interval * 7,
          );
          if (untilEnd != null && weekAnchor.isAfter(untilEnd)) break;
          if (count == null && !weekAnchor.isBefore(semesterEndExclusive)) {
            break;
          }

          for (final offset in sortedOffsets) {
            final candDate = DateTime(
              weekAnchor.year,
              weekAnchor.month,
              weekAnchor.day + offset,
            );
            final candDt = DateTime(
              candDate.year,
              candDate.month,
              candDate.day,
              start.dateTime.hour,
              start.dateTime.minute,
              start.dateTime.second,
            );
            if (candDt.isBefore(start.dateTime)) continue;
            if (untilEnd != null && candDt.isAfter(untilEnd)) {
              done = true;
              break;
            }
            if (count == null && !candDate.isBefore(semesterEndExclusive)) {
              done = true;
              break;
            }
            generated.add(candDt);
            if (generated.length >= occurrenceCap) {
              done = true;
              break;
            }
          }
        }
      } else if (freq == 'DAILY') {
        for (var step = 0; step < occurrenceCap; step++) {
          final candDate = DateTime(
            start.dateTime.year,
            start.dateTime.month,
            start.dateTime.day + step * interval,
          );
          final candDt = DateTime(
            candDate.year,
            candDate.month,
            candDate.day,
            start.dateTime.hour,
            start.dateTime.minute,
            start.dateTime.second,
          );
          if (untilEnd != null && candDt.isAfter(untilEnd)) break;
          if (count == null && !candDate.isBefore(semesterEndExclusive)) break;
          generated.add(candDt);
        }
      } else {
        if (freq != null && freq.isNotEmpty) {
          unsupportedFreq = freq;
        }
        generated.add(start.dateTime);
      }
    }

    // 合并 RDATE
    for (final rawList in event.rDates) {
      for (final token in rawList.raw.split(',')) {
        final parsed = _parseIcsDateTime(token, rawList.params);
        if (parsed != null) {
          generated.add(parsed.dateTime);
        }
      }
    }

    // 解析 EXDATE（按日期或精确到分钟排除）
    final excludedDateKeys = <String>{};
    final excludedDateTimeKeys = <String>{};
    for (final rawList in event.exDates) {
      for (final token in rawList.raw.split(',')) {
        final parsed = _parseIcsDateTime(token, rawList.params);
        if (parsed == null) continue;
        if (parsed.isAllDay) {
          excludedDateKeys.add(_dateKey(parsed.dateTime));
        } else {
          excludedDateTimeKeys.add(_dateTimeKey(parsed.dateTime));
        }
      }
    }

    final deduped = <String, DateTime>{};
    for (final dt in generated) {
      if (excludedDateKeys.contains(_dateKey(dt))) continue;
      if (excludedDateTimeKeys.contains(_dateTimeKey(dt))) continue;
      deduped.putIfAbsent(_dateTimeKey(dt), () => dt);
    }

    final result = deduped.values.toList()..sort();
    return _OccurrenceExpansion(
      starts: result,
      unsupportedFreq: unsupportedFreq,
    );
  }

  static TaskEventKind? _detectTaskKind(_RawVEvent event) {
    for (final rawCat in event.categories) {
      final cat = rawCat.trim().toLowerCase();
      if (cat == '考试' || cat == 'exam' || cat == 'exams') {
        return TaskEventKind.exam;
      }
      if (cat == 'ddl' ||
          cat == 'deadline' ||
          cat == '作业' ||
          cat == 'assignment' ||
          cat == 'homework') {
        return TaskEventKind.ddl;
      }
    }
    if (_taskExamPrefixPattern.hasMatch(event.summary)) {
      return TaskEventKind.exam;
    }
    if (_taskDdlPrefixPattern.hasMatch(event.summary)) {
      return TaskEventKind.ddl;
    }
    return null;
  }

  static String _stripTaskPrefix(String summary) {
    if (_taskExamPrefixPattern.hasMatch(summary)) {
      return summary.replaceFirst(_taskExamPrefixPattern, '').trim();
    }
    if (_taskDdlPrefixPattern.hasMatch(summary)) {
      return summary.replaceFirst(_taskDdlPrefixPattern, '').trim();
    }
    return summary.trim();
  }

  static _ParsedCourseDescription _extractCourseDescription(String raw) {
    if (raw.trim().isEmpty) {
      return const _ParsedCourseDescription(teacher: '', note: '');
    }
    var teacher = '';
    final noteLines = <String>[];
    for (final rawLine in raw.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (_generatedWeekLinePattern.hasMatch(line)) continue;

      final teacherMatch = _teacherLinePattern.firstMatch(line);
      if (teacherMatch != null) {
        if (teacher.isEmpty) {
          teacher = teacherMatch.group(1)!.trim();
        }
        continue;
      }

      final noteMatch = _noteLinePattern.firstMatch(line);
      if (noteMatch != null) {
        final content = noteMatch.group(1)!.trim();
        if (content.isNotEmpty) noteLines.add(content);
        continue;
      }

      noteLines.add(line);
    }
    return _ParsedCourseDescription(
      teacher: teacher,
      note: noteLines.join('\n'),
    );
  }

  static String _extractTaskNote(String raw) {
    if (raw.trim().isEmpty) return '';
    final noteLines = <String>[];
    for (final rawLine in raw.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (_taskMetaLinePattern.hasMatch(line)) continue;

      final noteMatch = _noteLinePattern.firstMatch(line);
      if (noteMatch != null) {
        final content = noteMatch.group(1)!.trim();
        if (content.isNotEmpty) noteLines.add(content);
        continue;
      }
      noteLines.add(line);
    }
    return noteLines.join('\n');
  }

  static List<_ResolvedTimeSlot> _prepareTimeSlots(List<TimeSlot> timeSlots) {
    final source = timeSlots.isNotEmpty ? timeSlots : defaultTimeSlots;
    final resolved = <_ResolvedTimeSlot>[];
    for (final slot in source) {
      final s = _parseHmMinutes(slot.startTime);
      final e = _parseHmMinutes(slot.endTime);
      if (s == null || e == null) continue;
      resolved.add(
        _ResolvedTimeSlot(period: slot.period, startMin: s, endMin: e),
      );
    }
    if (resolved.isEmpty) {
      return defaultTimeSlots
          .map(
            (slot) => _ResolvedTimeSlot(
              period: slot.period,
              startMin: _parseHmMinutes(slot.startTime)!,
              endMin: _parseHmMinutes(slot.endTime)!,
            ),
          )
          .toList(growable: false);
    }
    resolved.sort((a, b) => a.period.compareTo(b.period));
    return resolved;
  }

  static _SnappedPeriod _snapToPeriods(
    DateTime startDt,
    DateTime endDt,
    List<_ResolvedTimeSlot> slots,
  ) {
    final startMin = startDt.hour * 60 + startDt.minute;
    final int endMin;
    if (endDt.year == startDt.year &&
        endDt.month == startDt.month &&
        endDt.day == startDt.day &&
        endDt.isAfter(startDt)) {
      endMin = endDt.hour * 60 + endDt.minute;
    } else if (endDt.isAfter(startDt)) {
      endMin = 23 * 60 + 59;
    } else {
      endMin = (startMin + 45).clamp(0, 23 * 60 + 59);
    }

    var bestStart = slots.first;
    var bestStartDiff = (bestStart.startMin - startMin).abs();
    for (var i = 1; i < slots.length; i++) {
      final candidate = slots[i];
      final diff = (candidate.startMin - startMin).abs();
      if (diff < bestStartDiff) {
        bestStart = candidate;
        bestStartDiff = diff;
      }
    }

    var bestEnd = bestStart;
    var bestEndDiff = (bestEnd.endMin - endMin).abs();
    for (final candidate in slots) {
      if (candidate.period < bestStart.period) continue;
      final diff = (candidate.endMin - endMin).abs();
      if (diff < bestEndDiff) {
        bestEnd = candidate;
        bestEndDiff = diff;
      }
    }

    final duration = (bestEnd.period - bestStart.period + 1).clamp(1, 12);
    return _SnappedPeriod(
      startPeriod: bestStart.period,
      duration: duration,
      startDeltaMinutes: bestStartDiff,
    );
  }

  static int? _parseHmMinutes(String raw) {
    final parts = raw.trim().split(':');
    if (parts.length != 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null || h < 0 || h > 23 || m < 0 || m > 59) {
      return null;
    }
    return h * 60 + m;
  }

  static String _dateKey(DateTime dt) =>
      '${dt.year}-${dt.month}-${dt.day}';

  static String _dateTimeKey(DateTime dt) =>
      '${dt.year}-${dt.month}-${dt.day}T${dt.hour}:${dt.minute}';
}

class _ContentLine {
  const _ContentLine({
    required this.name,
    required this.params,
    required this.value,
  });

  final String name;
  final Map<String, String> params;
  final String value;
}

class _RawDateList {
  const _RawDateList(this.raw, this.params);

  final String raw;
  final Map<String, String> params;
}

class _RawVAlarm {
  String? triggerRaw;
  Map<String, String> triggerParams = const {};
}

class _RawVEvent {
  String? uid;
  String summary = '';
  String location = '';
  String description = '';
  String? dtStartRaw;
  Map<String, String> dtStartParams = const {};
  String? dtEndRaw;
  Map<String, String> dtEndParams = const {};
  String? durationRaw;
  String? rruleRaw;
  final List<_RawDateList> exDates = [];
  final List<_RawDateList> rDates = [];
  final List<String> categories = [];
  final List<_RawVAlarm> alarms = [];
  String? status;
}

class _ParsedIcsDateTime {
  const _ParsedIcsDateTime(this.dateTime, {required this.isAllDay});

  final DateTime dateTime;
  final bool isAllDay;
}

class _OccurrenceExpansion {
  const _OccurrenceExpansion({
    required this.starts,
    this.unsupportedFreq,
  });

  final List<DateTime> starts;
  final String? unsupportedFreq;
}

class _ParsedCourseDescription {
  const _ParsedCourseDescription({
    required this.teacher,
    required this.note,
  });

  final String teacher;
  final String note;
}

class _ResolvedTimeSlot {
  const _ResolvedTimeSlot({
    required this.period,
    required this.startMin,
    required this.endMin,
  });

  final int period;
  final int startMin;
  final int endMin;
}

class _SnappedPeriod {
  const _SnappedPeriod({
    required this.startPeriod,
    required this.duration,
    required this.startDeltaMinutes,
  });

  final int startPeriod;
  final int duration;
  final int startDeltaMinutes;
}

class _CourseGroupKey {
  const _CourseGroupKey({
    required this.name,
    required this.day,
    required this.startPeriod,
    required this.duration,
    required this.room,
  });

  final String name;
  final int day;
  final int startPeriod;
  final int duration;
  final String room;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _CourseGroupKey &&
          name == other.name &&
          day == other.day &&
          startPeriod == other.startPeriod &&
          duration == other.duration &&
          room == other.room;

  @override
  int get hashCode => Object.hash(name, day, startPeriod, duration, room);
}

class _CourseAccumulator {
  _CourseAccumulator({
    required this.key,
    required this.teacher,
    required this.note,
    required this.reminderMinutesBefore,
  });

  final _CourseGroupKey key;
  String teacher;
  String note;
  int reminderMinutesBefore;
  final Set<int> weeks = {};
}

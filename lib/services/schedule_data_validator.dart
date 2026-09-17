import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../models/course.dart';
import '../models/schedule_set.dart';
import '../models/time_slot.dart';
import '../utils/constants.dart';

/// A validation error that is safe to show directly to the user.
class ScheduleDataValidationException implements Exception {
  const ScheduleDataValidationException(this.message);

  final String message;

  @override
  String toString() => message;
}

class ValidatedScheduleImport {
  const ValidatedScheduleImport({
    required this.version,
    required this.scheduleSets,
    required this.courses,
    required this.timeSlots,
    required this.isLegacy,
  });

  final String version;
  final List<ScheduleSet> scheduleSets;
  final List<Course> courses;
  final List<TimeSlot> timeSlots;
  final bool isLegacy;
}

/// Central semantic validation for data entering the schedule domain.
///
/// Parsing and validation intentionally happen before callers open a write
/// transaction, so a malformed backup can never partially replace user data.
class ScheduleDataValidator {
  static const int maxBackupBytes = 10 * 1024 * 1024;
  static const int maxOcrCourses = 500;
  static const int maxScheduleSets = 100;
  static const int maxCourses = 10000;
  static const int maxTimeSlots = 48;

  static final RegExp _timePattern = RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$');
  static final RegExp _unsafeControlCharacters = RegExp(
    r'[\u0000-\u0008\u000B\u000C\u000E-\u001F]',
  );

  static ValidatedScheduleImport parseBackupJson(String jsonSource) {
    if (utf8.encode(jsonSource).length > maxBackupBytes) {
      _fail('备份文件过大，最大支持 10 MB');
    }

    dynamic decoded;
    try {
      decoded = jsonDecode(jsonSource);
    } on FormatException {
      _fail('备份文件不是有效的 JSON');
    }
    final root = _asStringMap(decoded, '备份文件');

    final versionValue = root['version'];
    final version = versionValue == null
        ? '1.0'
        : _readString(versionValue, 'version', maxLength: 16);
    if (version != '1.0' && version != '2.0') {
      _fail('不支持的备份版本：$version');
    }

    final rawSets = root['scheduleSets'];
    if (rawSets != null && rawSets is! List) {
      _fail('scheduleSets 字段必须是数组');
    }
    final isLegacy = rawSets == null || (rawSets as List).isEmpty;
    final scheduleSets = <ScheduleSet>[];
    final scheduleSetIds = <String>{};
    if (!isLegacy) {
      if (rawSets.length > maxScheduleSets) {
        _fail('课表集数量超过上限（$maxScheduleSets 个）');
      }
      for (var index = 0; index < rawSets.length; index++) {
        final label = 'scheduleSets[$index]';
        final map = _asStringMap(rawSets[index], label);
        final id = _readId(map['id'], '$label.id');
        if (!scheduleSetIds.add(id)) {
          _fail('$label.id 与其他课表集重复');
        }
        final name = _readString(
          map['name'],
          '$label.name',
          maxLength: 100,
          nonBlank: true,
        );
        final semesterStartRaw = _readString(
          map['semesterStart'],
          '$label.semesterStart',
          maxLength: 64,
        );
        final semesterStart = DateTime.tryParse(semesterStartRaw);
        if (semesterStart == null ||
            semesterStart.year < 1970 ||
            semesterStart.year > 2200) {
          _fail('$label.semesterStart 不是有效日期');
        }
        final sortOrder = _readInt(
          map['sortOrder'],
          '$label.sortOrder',
          defaultValue: 0,
          min: 0,
          max: 100000,
        );
        scheduleSets.add(
          ScheduleSet(
            id: id,
            name: name,
            semesterStart: semesterStart,
            sortOrder: sortOrder,
          ),
        );
      }
    }

    final rawCourses = root['courses'];
    if (rawCourses is! List) {
      _fail('courses 字段必须是数组');
    }
    if (rawCourses.length > maxCourses) {
      _fail('课程数量超过上限（$maxCourses 门）');
    }

    final courses = <Course>[];
    final courseIds = <String>{};
    for (var index = 0; index < rawCourses.length; index++) {
      final label = 'courses[$index]';
      final map = _asStringMap(rawCourses[index], label);
      var id = _readOptionalString(
        map['id'],
        '$label.id',
        defaultValue: '',
        maxLength: 128,
      );
      if (id.trim().isEmpty) {
        if (!isLegacy) _fail('$label.id 不能为空');
        id = const Uuid().v4();
      }
      if (!courseIds.add(id)) {
        _fail('$label.id 与其他课程重复');
      }

      final scheduleSetId = isLegacy
          ? defaultSetId
          : _readId(map['scheduleSetId'], '$label.scheduleSetId');
      if (!isLegacy && !scheduleSetIds.contains(scheduleSetId)) {
        _fail('$label.scheduleSetId 找不到对应的课表集');
      }

      courses.add(
        _parseCourse(
          map,
          label: label,
          id: id,
          scheduleSetId: scheduleSetId,
          allowLegacyWeeks: true,
        ),
      );
    }

    final rawTimeSlots = root['timeSlots'];
    if (rawTimeSlots != null && rawTimeSlots is! List) {
      _fail('timeSlots 字段必须是数组');
    }
    final timeSlots = rawTimeSlots == null
        ? <TimeSlot>[]
        : _parseTimeSlots(rawTimeSlots as List);
    if (timeSlots.isNotEmpty) {
      ensureCoursesFitTimeSlots(courses, timeSlots);
    }

    return ValidatedScheduleImport(
      version: version,
      scheduleSets: scheduleSets,
      courses: courses,
      timeSlots: timeSlots,
      isLegacy: isLegacy,
    );
  }

  static List<Course> parseOcrCourses(
    dynamic rawCourses, {
    required String Function() idFactory,
    required int Function() colorFactory,
  }) {
    if (rawCourses is! List) {
      _fail('模型返回的 courses 字段必须是数组');
    }
    if (rawCourses.length > maxOcrCourses) {
      _fail('模型返回的课程过多（最多 $maxOcrCourses 门）');
    }

    final result = <Course>[];
    for (var index = 0; index < rawCourses.length; index++) {
      final label = '第 ${index + 1} 门课程';
      final map = _asStringMap(rawCourses[index], label);
      result.add(
        _parseCourse(
          map,
          label: label,
          id: idFactory(),
          scheduleSetId: '',
          colorOverride: colorFactory(),
          requireCoreFields: true,
          defaultAllWeeks: true,
        ),
      );
    }
    return result;
  }

  static void ensureCoursesFitTimeSlots(
    Iterable<Course> courses,
    List<TimeSlot> timeSlots,
  ) {
    if (timeSlots.isEmpty) {
      _fail('时间表不能为空');
    }
    final maxPeriod = timeSlots.last.period;
    for (final course in courses) {
      if (course.endPeriod > maxPeriod) {
        _fail('课程“${course.name}”的节次超出时间表范围（最多 $maxPeriod 节）');
      }
    }
  }

  static Course _parseCourse(
    Map<String, dynamic> map, {
    required String label,
    required String id,
    required String scheduleSetId,
    bool allowLegacyWeeks = false,
    bool requireCoreFields = false,
    bool defaultAllWeeks = false,
    int? colorOverride,
  }) {
    final name = _readString(
      map['name'],
      '$label.name',
      maxLength: 200,
      nonBlank: true,
    );
    final room = _readOptionalString(
      map['room'],
      '$label.room',
      defaultValue: '',
      maxLength: 200,
    );
    final teacher = _readOptionalString(
      map['teacher'],
      '$label.teacher',
      defaultValue: '',
      maxLength: 200,
    );
    final note = _readOptionalString(
      map['note'],
      '$label.note',
      defaultValue: '',
      maxLength: 2000,
    );
    final day = _readInt(
      map['day'],
      '$label.day',
      defaultValue: requireCoreFields ? null : null,
      min: 1,
      max: 7,
    );
    final startPeriod = _readInt(
      map['startPeriod'],
      '$label.startPeriod',
      defaultValue: requireCoreFields ? null : null,
      min: 1,
      max: maxTimeSlots,
    );
    final duration = _readInt(
      map['duration'],
      '$label.duration',
      defaultValue: 2,
      min: 1,
      max: maxTimeSlots,
    );
    if (startPeriod + duration - 1 > maxTimeSlots) {
      _fail('$label 的结束节次不能超过 $maxTimeSlots');
    }

    final activeWeeks = _parseActiveWeeks(
      map,
      label: label,
      allowLegacyWeeks: allowLegacyWeeks,
      defaultAllWeeks: defaultAllWeeks,
    );
    final color = colorOverride ??
        _readInt(
          map['colorValue'],
          '$label.colorValue',
          defaultValue: 0xFF4CAF50,
          min: 0,
          max: 0xFFFFFFFF,
        );
    final reminder = _readInt(
      map['reminderMinutesBefore'],
      '$label.reminderMinutesBefore',
      defaultValue: 15,
      min: 0,
      max: 1440,
    );

    return Course(
      id: id,
      name: name,
      room: room,
      teacher: teacher,
      day: day,
      startPeriod: startPeriod,
      duration: duration,
      activeWeeks: activeWeeks,
      colorValue: color,
      note: note,
      scheduleSetId: scheduleSetId,
      reminderMinutesBefore: reminder,
    );
  }

  static List<int> _parseActiveWeeks(
    Map<String, dynamic> map, {
    required String label,
    required bool allowLegacyWeeks,
    required bool defaultAllWeeks,
  }) {
    dynamic rawWeeks = map['activeWeeks'];
    if (rawWeeks is String) {
      try {
        rawWeeks = jsonDecode(rawWeeks);
      } on FormatException {
        _fail('$label.activeWeeks 不是有效数组');
      }
    }

    if (rawWeeks == null || (rawWeeks is List && rawWeeks.isEmpty)) {
      if (allowLegacyWeeks &&
          (map.containsKey('startWeek') ||
              map.containsKey('endWeek') ||
              map.containsKey('weekType'))) {
        final startWeek = _readInt(
          map['startWeek'],
          '$label.startWeek',
          defaultValue: 1,
          min: 1,
          max: maxWeekCount,
        );
        final endWeek = _readInt(
          map['endWeek'],
          '$label.endWeek',
          defaultValue: 20,
          min: 1,
          max: maxWeekCount,
        );
        if (endWeek < startWeek) {
          _fail('$label.endWeek 不能早于 startWeek');
        }
        final weekType = _readInt(
          map['weekType'],
          '$label.weekType',
          defaultValue: 0,
          min: 0,
          max: 2,
        );
        return [
          for (var week = startWeek; week <= endWeek; week++)
            if (weekType == 0 ||
                (weekType == 1 && week.isOdd) ||
                (weekType == 2 && week.isEven))
              week,
        ];
      }
      if (defaultAllWeeks) {
        return List<int>.generate(maxWeekCount, (index) => index + 1);
      }
      _fail('$label.activeWeeks 不能为空');
    }
    if (rawWeeks is! List) {
      _fail('$label.activeWeeks 必须是整数数组');
    }

    final weeks = <int>[];
    final uniqueWeeks = <int>{};
    for (var index = 0; index < rawWeeks.length; index++) {
      final week = _readInt(
        rawWeeks[index],
        '$label.activeWeeks[$index]',
        min: 1,
        max: maxWeekCount,
      );
      if (!uniqueWeeks.add(week)) {
        _fail('$label.activeWeeks 包含重复周次 $week');
      }
      weeks.add(week);
    }
    weeks.sort();
    return weeks;
  }

  static List<TimeSlot> _parseTimeSlots(List<dynamic> rawTimeSlots) {
    if (rawTimeSlots.length > maxTimeSlots) {
      _fail('时间段数量超过上限（$maxTimeSlots 个）');
    }
    final slots = <TimeSlot>[];
    final periods = <int>{};
    for (var index = 0; index < rawTimeSlots.length; index++) {
      final label = 'timeSlots[$index]';
      final map = _asStringMap(rawTimeSlots[index], label);
      final period = _readInt(
        map['period'],
        '$label.period',
        min: 1,
        max: maxTimeSlots,
      );
      if (!periods.add(period)) {
        _fail('$label.period 与其他时间段重复');
      }
      final startTime = _readString(
        map['startTime'],
        '$label.startTime',
        maxLength: 5,
      );
      final endTime = _readString(
        map['endTime'],
        '$label.endTime',
        maxLength: 5,
      );
      if (!_timePattern.hasMatch(startTime)) {
        _fail('$label.startTime 必须使用 HH:mm 格式');
      }
      if (!_timePattern.hasMatch(endTime)) {
        _fail('$label.endTime 必须使用 HH:mm 格式');
      }
      if (_minutes(endTime) <= _minutes(startTime)) {
        _fail('$label 的结束时间必须晚于开始时间');
      }
      slots.add(
        TimeSlot(period: period, startTime: startTime, endTime: endTime),
      );
    }

    slots.sort((a, b) => a.period.compareTo(b.period));
    int? previousEnd;
    for (var index = 0; index < slots.length; index++) {
      final slot = slots[index];
      if (slot.period != index + 1) {
        _fail('时间段节次必须从 1 开始连续排列');
      }
      final start = _minutes(slot.startTime);
      if (previousEnd != null && start < previousEnd) {
        _fail('第 ${slot.period} 节与前一节时间重叠');
      }
      previousEnd = _minutes(slot.endTime);
    }
    return slots;
  }

  static int _minutes(String time) {
    final parts = time.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }

  static Map<String, dynamic> _asStringMap(dynamic value, String label) {
    if (value is! Map) _fail('$label 必须是对象');
    final result = <String, dynamic>{};
    for (final entry in value.entries) {
      if (entry.key is! String) _fail('$label 包含无效字段名');
      result[entry.key as String] = entry.value;
    }
    return result;
  }

  static String _readId(dynamic value, String label) {
    final id = _readString(value, label, maxLength: 128, nonBlank: true);
    if (id != id.trim()) _fail('$label 首尾不能包含空格');
    return id;
  }

  static String _readString(
    dynamic value,
    String label, {
    required int maxLength,
    bool nonBlank = false,
  }) {
    if (value is! String) _fail('$label 必须是字符串');
    if (value.length > maxLength) _fail('$label 过长（最多 $maxLength 个字符）');
    if (_unsafeControlCharacters.hasMatch(value)) _fail('$label 包含无效控制字符');
    if (nonBlank && value.trim().isEmpty) _fail('$label 不能为空');
    return value;
  }

  static String _readOptionalString(
    dynamic value,
    String label, {
    required String defaultValue,
    required int maxLength,
  }) {
    if (value == null) return defaultValue;
    return _readString(value, label, maxLength: maxLength);
  }

  static int _readInt(
    dynamic value,
    String label, {
    int? defaultValue,
    required int min,
    required int max,
  }) {
    if (value == null) {
      if (defaultValue != null) return defaultValue;
      _fail('$label 不能为空');
    }
    if (value is! num || !value.isFinite || value != value.roundToDouble()) {
      _fail('$label 必须是整数');
    }
    final result = value.toInt();
    if (result < min || result > max) {
      _fail('$label 必须在 $min 到 $max 之间');
    }
    return result;
  }

  static Never _fail(String message) {
    throw ScheduleDataValidationException(message);
  }
}

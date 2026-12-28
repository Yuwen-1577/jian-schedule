import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../models/course.dart';
import '../models/schedule_set.dart';
import '../models/time_slot.dart';
import '../models/workspace/workspace_models.dart';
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

/// 完整的 V3 工作台 8 表校验后备份数据（涵盖学期、作息、课程、排课、DDL/考试、笔记、题库、作答记录）。
class ValidatedWorkspaceBackupV3 {
  const ValidatedWorkspaceBackupV3({
    required this.version,
    this.activeSemesterId,
    required this.semesters,
    required this.semesterTimeSlots,
    required this.subjects,
    required this.scheduleSlots,
    required this.taskEvents,
    required this.courseNotes,
    required this.quizQuestions,
    required this.quizAttempts,
  });

  final String version;
  final String? activeSemesterId;
  final List<Semester> semesters;
  final List<SemesterTimeSlot> semesterTimeSlots;
  final List<Subject> subjects;
  final List<ScheduleSlot> scheduleSlots;
  final List<TaskEvent> taskEvents;
  final List<CourseNote> courseNotes;
  final List<QuizQuestion> quizQuestions;
  final List<QuizAttempt> quizAttempts;

  List<String> get previewSubjectNames =>
      subjects.take(5).map((s) => s.name).where((n) => n.isNotEmpty).toList();
}

/// 统一备份解析结果：同时兼容 v3.0 全量工作台备份与 v1.0 / v2.0 历史课表备份。
class ValidatedBackupEnvelope {
  const ValidatedBackupEnvelope.v3(ValidatedWorkspaceBackupV3 backup)
    : v3 = backup,
      legacy = null;

  const ValidatedBackupEnvelope.legacy(ValidatedScheduleImport backup)
    : v3 = null,
      legacy = backup;

  final ValidatedWorkspaceBackupV3? v3;
  final ValidatedScheduleImport? legacy;

  bool get isV3 => v3 != null;
  String get version => v3?.version ?? legacy!.version;
}

/// Central semantic validation for data entering the schedule domain.
///
/// Parsing and validation intentionally happen before callers open a write
/// transaction, so a malformed backup can never partially replace user data.
class ScheduleDataValidator {
  static const int maxBackupBytes = 10 * 1024 * 1024;
  static const int maxV3BackupBytes = 25 * 1024 * 1024;
  static const int maxOcrCourses = 500;
  static const int maxScheduleSets = 100;
  static const int maxSubjects = 5000;
  static const int maxCourses = 10000;
  static const int maxTimeSlots = 48;
  static const int maxTasks = 20000;
  static const int maxNotes = 20000;
  static const int maxQuizQuestions = 50000;
  static const int maxQuizAttempts = 50000;

  static final RegExp _timePattern = RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$');
  static final RegExp _unsafeControlCharacters = RegExp(
    r'[\u0000-\u0008\u000B\u000C\u000E-\u001F]',
  );

  /// 统一入口：自动识别并严格校验 v3.0 全量工作台备份或 v1.0 / v2.0 历史课表备份。
  static ValidatedBackupEnvelope parseAnyBackupJson(String jsonSource) {
    final byteLen = utf8.encode(jsonSource).length;
    if (byteLen > maxV3BackupBytes) {
      _fail('备份文件过大，最大支持 25 MB');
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

    if (version == '3.0') {
      return ValidatedBackupEnvelope.v3(_parseV3Root(root));
    }
    if (version == '1.0' || version == '2.0') {
      return ValidatedBackupEnvelope.legacy(parseBackupJson(jsonSource));
    }
    _fail('不支持的备份版本：$version');
  }

  /// 校验并解析 v3.0 全量 8 表工作台备份 JSON（包含外键完整性、字段边界与作息连续性检查）。
  static ValidatedWorkspaceBackupV3 parseWorkspaceBackupV3(String jsonSource) {
    if (utf8.encode(jsonSource).length > maxV3BackupBytes) {
      _fail('备份文件过大，最大支持 25 MB');
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(jsonSource);
    } on FormatException {
      _fail('备份文件不是有效的 JSON');
    }
    final root = _asStringMap(decoded, '备份文件');
    final version = _readString(root['version'], 'version', maxLength: 16);
    if (version != '3.0') {
      _fail('不是 v3.0 工作台备份（实际版本：$version）');
    }
    return _parseV3Root(root);
  }

  static ValidatedWorkspaceBackupV3 _parseV3Root(Map<String, dynamic> root) {
    final nowUtc = DateTime.now().toUtc();

    final rawSemesters = root['semesters'];
    if (rawSemesters is! List || rawSemesters.isEmpty) {
      _fail('semesters 字段必须是非空数组');
    }
    if (rawSemesters.length > maxScheduleSets) {
      _fail('学期数量超过上限（$maxScheduleSets 个）');
    }

    final semesters = <Semester>[];
    final semesterIds = <String>{};
    for (var i = 0; i < rawSemesters.length; i++) {
      final label = 'semesters[$i]';
      final map = _asStringMap(rawSemesters[i], label);
      final id = _readId(map['id'], '$label.id');
      if (!semesterIds.add(id)) {
        _fail('$label.id 与其他学期重复');
      }
      final name = _readString(
        map['name'],
        '$label.name',
        maxLength: 100,
        nonBlank: true,
      );
      final startRaw = _readString(
        map['semester_start'] ?? map['semesterStart'],
        '$label.semester_start',
        maxLength: 64,
      );
      final semStart = DateTime.tryParse(startRaw);
      if (semStart == null || semStart.year < 1970 || semStart.year > 2200) {
        _fail('$label.semester_start 不是有效日期');
      }
      final maxWeeks = _readInt(
        map['max_weeks'] ?? map['maxWeeks'],
        '$label.max_weeks',
        defaultValue: maxWeekCount,
        min: 1,
        max: 52,
      );
      final sortOrder = _readInt(
        map['sort_order'] ?? map['sortOrder'],
        '$label.sort_order',
        defaultValue: i,
        min: 0,
        max: 100000,
      );
      semesters.add(
        Semester(
          id: id,
          name: name,
          semesterStart: semStart,
          maxWeeks: maxWeeks,
          sortOrder: sortOrder,
          sync: _parseBackupSyncMetadata(map, nowUtc),
        ),
      );
    }

    String? activeSemesterId;
    final rawActiveSemId = root['activeSemesterId'] ?? root['active_semester_id'];
    if (rawActiveSemId != null && rawActiveSemId.toString().trim().isNotEmpty) {
      final parsedActive = _readId(rawActiveSemId, 'activeSemesterId');
      if (semesterIds.contains(parsedActive)) {
        activeSemesterId = parsedActive;
      }
    }

    // 2. 学期作息时间段（每个学期独立校验连续 1..N 且不重叠）
    final rawTimeSlots =
        root['semesterTimeSlots'] ?? root['semester_time_slots'] ?? const [];
    if (rawTimeSlots is! List) {
      _fail('semesterTimeSlots 字段必须是数组');
    }
    if (rawTimeSlots.length > maxScheduleSets * maxTimeSlots) {
      _fail('作息时间段记录数量超过上限');
    }
    final semesterTimeSlots = <SemesterTimeSlot>[];
    final timeSlotIds = <String>{};
    final timeSlotsBySemester = <String, List<SemesterTimeSlot>>{};
    for (var i = 0; i < rawTimeSlots.length; i++) {
      final label = 'semesterTimeSlots[$i]';
      final map = _asStringMap(rawTimeSlots[i], label);
      final id = _readId(map['id'], '$label.id');
      if (!timeSlotIds.add(id)) {
        _fail('$label.id 重复');
      }
      final semesterId = _readId(
        map['semester_id'] ?? map['semesterId'],
        '$label.semester_id',
      );
      if (!semesterIds.contains(semesterId)) {
        _fail('$label.semester_id 找不到对应的学期');
      }
      final period = _readInt(
        map['period'],
        '$label.period',
        min: 1,
        max: maxTimeSlots,
      );
      final startTime = _readString(
        map['start_time'] ?? map['startTime'],
        '$label.start_time',
        maxLength: 5,
      );
      final endTime = _readString(
        map['end_time'] ?? map['endTime'],
        '$label.end_time',
        maxLength: 5,
      );
      if (!_timePattern.hasMatch(startTime)) {
        _fail('$label.start_time 必须使用 HH:mm 格式');
      }
      if (!_timePattern.hasMatch(endTime)) {
        _fail('$label.end_time 必须使用 HH:mm 格式');
      }
      if (_minutes(endTime) <= _minutes(startTime)) {
        _fail('$label 的结束时间必须晚于开始时间');
      }
      final slot = SemesterTimeSlot(
        id: id,
        semesterId: semesterId,
        period: period,
        startTime: startTime,
        endTime: endTime,
        sync: _parseBackupSyncMetadata(map, nowUtc),
      );
      semesterTimeSlots.add(slot);
      timeSlotsBySemester.putIfAbsent(semesterId, () => []).add(slot);
    }

    final maxPeriodBySemester = <String, int>{};
    for (final entry in timeSlotsBySemester.entries) {
      final list = List<SemesterTimeSlot>.from(entry.value)
        ..sort((a, b) => a.period.compareTo(b.period));
      final seenPeriods = <int>{};
      int? prevEnd;
      for (var i = 0; i < list.length; i++) {
        final slot = list[i];
        if (!seenPeriods.add(slot.period)) {
          _fail('学期 ${entry.key} 存在重复的节次 ${slot.period}');
        }
        if (slot.period != i + 1) {
          _fail('学期 ${entry.key} 的作息节次必须从 1 开始连续排列');
        }
        final startMin = _minutes(slot.startTime);
        if (prevEnd != null && startMin < prevEnd) {
          _fail('学期 ${entry.key} 第 ${slot.period} 节与前一节时间重叠');
        }
        prevEnd = _minutes(slot.endTime);
      }
      maxPeriodBySemester[entry.key] = list.last.period;
    }

    // 3. 课程主体 subjects（允许无排课但挂有笔记/题库的课程）
    final rawSubjects = root['subjects'] ?? const [];
    if (rawSubjects is! List) {
      _fail('subjects 字段必须是数组');
    }
    if (rawSubjects.length > maxSubjects) {
      _fail('课程数量超过上限（$maxSubjects 门）');
    }
    final subjects = <Subject>[];
    final subjectIds = <String>{};
    final subjectSemesterById = <String, String>{};
    for (var i = 0; i < rawSubjects.length; i++) {
      final label = 'subjects[$i]';
      final map = _asStringMap(rawSubjects[i], label);
      final id = _readId(map['id'], '$label.id');
      if (!subjectIds.add(id)) {
        _fail('$label.id 重复');
      }
      final semesterId = _readId(
        map['semester_id'] ?? map['semesterId'],
        '$label.semester_id',
      );
      if (!semesterIds.contains(semesterId)) {
        _fail('$label.semester_id 找不到对应的学期');
      }
      final name = _readString(
        map['name'],
        '$label.name',
        maxLength: 200,
        nonBlank: true,
      );
      final teacher = _readOptionalString(
        map['teacher'],
        '$label.teacher',
        defaultValue: '',
        maxLength: 200,
      );
      final colorValue = _readInt(
        map['color_value'] ?? map['colorValue'],
        '$label.color_value',
        defaultValue: 0xFF4CAF50,
        min: 0,
        max: 0xFFFFFFFF,
      );
      final note = _readOptionalString(
        map['note'],
        '$label.note',
        defaultValue: '',
        maxLength: 10000,
      );
      subjectSemesterById[id] = semesterId;
      subjects.add(
        Subject(
          id: id,
          semesterId: semesterId,
          name: name,
          teacher: teacher,
          colorValue: colorValue,
          note: note,
          sync: _parseBackupSyncMetadata(map, nowUtc),
        ),
      );
    }

    // 4. 排课节次 scheduleSlots
    final rawScheduleSlots =
        root['scheduleSlots'] ?? root['schedule_slots'] ?? const [];
    if (rawScheduleSlots is! List) {
      _fail('scheduleSlots 字段必须是数组');
    }
    if (rawScheduleSlots.length > maxCourses) {
      _fail('排课记录数量超过上限（$maxCourses 条）');
    }
    final scheduleSlots = <ScheduleSlot>[];
    final scheduleSlotIds = <String>{};
    for (var i = 0; i < rawScheduleSlots.length; i++) {
      final label = 'scheduleSlots[$i]';
      final map = _asStringMap(rawScheduleSlots[i], label);
      final id = _readId(map['id'], '$label.id');
      if (!scheduleSlotIds.add(id)) {
        _fail('$label.id 重复');
      }
      final subjectId = _readId(
        map['subject_id'] ?? map['subjectId'],
        '$label.subject_id',
      );
      final semId = subjectSemesterById[subjectId];
      if (semId == null) {
        _fail('$label.subject_id 找不到对应的课程');
      }
      final day = _readInt(map['day'], '$label.day', min: 1, max: 7);
      final startPeriod = _readInt(
        map['start_period'] ?? map['startPeriod'],
        '$label.start_period',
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
      final maxAllowedPeriod =
          maxPeriodBySemester[semId] ?? defaultTimeSlots.length;
      if (startPeriod + duration - 1 > maxAllowedPeriod) {
        _fail('$label 的结束节次超出所属学期的时间表范围（最多 $maxAllowedPeriod 节）');
      }
      final room = _readOptionalString(
        map['room'],
        '$label.room',
        defaultValue: '',
        maxLength: 200,
      );
      final activeWeeks = _parseV3ActiveWeeks(
        map['active_weeks'] ?? map['activeWeeks'],
        label: label,
      );
      final reminder = _readInt(
        map['reminder_minutes_before'] ?? map['reminderMinutesBefore'],
        '$label.reminder_minutes_before',
        defaultValue: 15,
        min: 0,
        max: 1440,
      );
      scheduleSlots.add(
        ScheduleSlot(
          id: id,
          subjectId: subjectId,
          day: day,
          startPeriod: startPeriod,
          duration: duration,
          room: room,
          activeWeeks: activeWeeks,
          reminderMinutesBefore: reminder,
          sync: _parseBackupSyncMetadata(map, nowUtc),
        ),
      );
    }

    // 5. DDL / 考试 taskEvents
    final rawTasks = root['taskEvents'] ?? root['task_events'] ?? const [];
    if (rawTasks is! List) {
      _fail('taskEvents 字段必须是数组');
    }
    if (rawTasks.length > maxTasks) {
      _fail('DDL/考试数量超过上限（$maxTasks 条）');
    }
    final taskEvents = <TaskEvent>[];
    final taskIds = <String>{};
    for (var i = 0; i < rawTasks.length; i++) {
      final label = 'taskEvents[$i]';
      final map = _asStringMap(rawTasks[i], label);
      final id = _readId(map['id'], '$label.id');
      if (!taskIds.add(id)) {
        _fail('$label.id 重复');
      }
      final semesterId = _readId(
        map['semester_id'] ?? map['semesterId'],
        '$label.semester_id',
      );
      if (!semesterIds.contains(semesterId)) {
        _fail('$label.semester_id 找不到对应的学期');
      }
      final rawSubjectId = map['subject_id'] ?? map['subjectId'];
      String? subjectId;
      if (rawSubjectId != null && rawSubjectId.toString().trim().isNotEmpty) {
        subjectId = _readId(rawSubjectId, '$label.subject_id');
        final subjSem = subjectSemesterById[subjectId];
        if (subjSem == null) {
          _fail('$label.subject_id 找不到对应的课程');
        }
        if (subjSem != semesterId) {
          _fail('$label.subject_id 不属于该任务所在学期');
        }
      }
      final kindRaw = _readOptionalString(
        map['kind'],
        '$label.kind',
        defaultValue: 'ddl',
        maxLength: 16,
      );
      if (kindRaw != 'ddl' && kindRaw != 'exam') {
        _fail('$label.kind 必须是 ddl 或 exam');
      }
      final title = _readOptionalString(
        map['title'],
        '$label.title',
        defaultValue: '',
        maxLength: 300,
      );
      final dueAtRaw = _readString(
        map['due_at'] ?? map['dueAt'],
        '$label.due_at',
        maxLength: 64,
      );
      final dueAt = DateTime.tryParse(dueAtRaw);
      if (dueAt == null) {
        _fail('$label.due_at 不是有效时间');
      }
      final location = _readOptionalString(
        map['location'],
        '$label.location',
        defaultValue: '',
        maxLength: 300,
      );
      final note = _readOptionalString(
        map['note'],
        '$label.note',
        defaultValue: '',
        maxLength: 10000,
      );
      final isDone = _readBool(
        map['is_done'] ?? map['isDone'],
        '$label.is_done',
        defaultValue: false,
      );
      final reminder = _readInt(
        map['reminder_minutes_before'] ?? map['reminderMinutesBefore'],
        '$label.reminder_minutes_before',
        defaultValue: 60,
        min: 0,
        max: 43200,
      );
      taskEvents.add(
        TaskEvent(
          id: id,
          semesterId: semesterId,
          subjectId: subjectId,
          kind: TaskEventKind.fromValue(kindRaw),
          title: title,
          dueAt: dueAt.toLocal(),
          location: location,
          note: note,
          isDone: isDone,
          reminderMinutesBefore: reminder,
          sync: _parseBackupSyncMetadata(map, nowUtc),
        ),
      );
    }

    // 6. 课程 Markdown 笔记 courseNotes
    final rawNotes = root['courseNotes'] ?? root['course_notes'] ?? const [];
    if (rawNotes is! List) {
      _fail('courseNotes 字段必须是数组');
    }
    if (rawNotes.length > maxNotes) {
      _fail('笔记数量超过上限（$maxNotes 篇）');
    }
    final courseNotes = <CourseNote>[];
    final noteIds = <String>{};
    for (var i = 0; i < rawNotes.length; i++) {
      final label = 'courseNotes[$i]';
      final map = _asStringMap(rawNotes[i], label);
      final id = _readId(map['id'], '$label.id');
      if (!noteIds.add(id)) {
        _fail('$label.id 重复');
      }
      final subjectId = _readId(
        map['subject_id'] ?? map['subjectId'],
        '$label.subject_id',
      );
      if (!subjectIds.contains(subjectId)) {
        _fail('$label.subject_id 找不到对应的课程');
      }
      final title = _readOptionalString(
        map['title'],
        '$label.title',
        defaultValue: '',
        maxLength: 300,
      );
      final markdown = _readOptionalString(
        map['markdown'],
        '$label.markdown',
        defaultValue: '',
        maxLength: 200000,
      );
      final isPinned = _readBool(
        map['is_pinned'] ?? map['isPinned'],
        '$label.is_pinned',
        defaultValue: false,
      );
      courseNotes.add(
        CourseNote(
          id: id,
          subjectId: subjectId,
          title: title,
          markdown: markdown,
          isPinned: isPinned,
          sync: _parseBackupSyncMetadata(map, nowUtc),
        ),
      );
    }

    // 7. 课程题库 quizQuestions
    final rawQuestions =
        root['quizQuestions'] ?? root['quiz_questions'] ?? const [];
    if (rawQuestions is! List) {
      _fail('quizQuestions 字段必须是数组');
    }
    if (rawQuestions.length > maxQuizQuestions) {
      _fail('题库数量超过上限（$maxQuizQuestions 道）');
    }
    final quizQuestions = <QuizQuestion>[];
    final questionIds = <String>{};
    for (var i = 0; i < rawQuestions.length; i++) {
      final label = 'quizQuestions[$i]';
      final map = _asStringMap(rawQuestions[i], label);
      final id = _readId(map['id'], '$label.id');
      if (!questionIds.add(id)) {
        _fail('$label.id 重复');
      }
      final subjectId = _readId(
        map['subject_id'] ?? map['subjectId'],
        '$label.subject_id',
      );
      if (!subjectIds.contains(subjectId)) {
        _fail('$label.subject_id 找不到对应的课程');
      }
      final chapter = _readOptionalString(
        map['chapter'],
        '$label.chapter',
        defaultValue: '未分章',
        maxLength: 200,
      );
      final kindRaw = _readOptionalString(
        map['kind'],
        '$label.kind',
        defaultValue: 'single',
        maxLength: 24,
      );
      if (!const {'single', 'multi', 'judge', 'flashcard'}.contains(kindRaw)) {
        _fail('$label.kind 无效：$kindRaw');
      }
      final stem = _readString(
        map['stem'],
        '$label.stem',
        maxLength: 10000,
        nonBlank: true,
      );
      final options = _parseQuizOptions(map['options'], '$label.options');
      final answer = _readOptionalString(
        map['answer'],
        '$label.answer',
        defaultValue: '',
        maxLength: 10000,
      );
      final explanation = _readOptionalString(
        map['explanation'],
        '$label.explanation',
        defaultValue: '',
        maxLength: 20000,
      );
      quizQuestions.add(
        QuizQuestion(
          id: id,
          subjectId: subjectId,
          chapter: chapter.trim().isEmpty ? '未分章' : chapter,
          kind: QuizQuestionKind.fromValue(kindRaw),
          stem: stem,
          options: options,
          answer: answer,
          explanation: explanation,
          sync: _parseBackupSyncMetadata(map, nowUtc),
        ),
      );
    }

    // 8. 作答与错题记录 quizAttempts
    final rawAttempts =
        root['quizAttempts'] ?? root['quiz_attempts'] ?? const [];
    if (rawAttempts is! List) {
      _fail('quizAttempts 字段必须是数组');
    }
    if (rawAttempts.length > maxQuizAttempts) {
      _fail('作答记录数量超过上限（$maxQuizAttempts 条）');
    }
    final quizAttempts = <QuizAttempt>[];
    final attemptIds = <String>{};
    final attemptedQuestionIds = <String>{};
    for (var i = 0; i < rawAttempts.length; i++) {
      final label = 'quizAttempts[$i]';
      final map = _asStringMap(rawAttempts[i], label);
      final id = _readId(map['id'], '$label.id');
      if (!attemptIds.add(id)) {
        _fail('$label.id 重复');
      }
      final questionId = _readId(
        map['question_id'] ?? map['questionId'],
        '$label.question_id',
      );
      if (!questionIds.contains(questionId)) {
        _fail('$label.question_id 找不到对应的题目');
      }
      if (!attemptedQuestionIds.add(questionId)) {
        _fail('$label.question_id 存在重复的作答记录');
      }
      final isWrong = _readBool(
        map['is_wrong'] ?? map['isWrong'],
        '$label.is_wrong',
        defaultValue: false,
      );
      final wrongCount = _readInt(
        map['wrong_count'] ?? map['wrongCount'],
        '$label.wrong_count',
        defaultValue: 0,
        min: 0,
        max: 1000000,
      );
      final correctCount = _readInt(
        map['correct_count'] ?? map['correctCount'],
        '$label.correct_count',
        defaultValue: 0,
        min: 0,
        max: 1000000,
      );
      final reviewedRaw = _readOptionalString(
        map['last_reviewed_at'] ?? map['lastReviewedAt'],
        '$label.last_reviewed_at',
        defaultValue: nowUtc.toIso8601String(),
        maxLength: 64,
      );
      final reviewedAt = DateTime.tryParse(reviewedRaw)?.toUtc();
      if (reviewedAt == null) {
        _fail('$label.last_reviewed_at 不是有效时间');
      }
      quizAttempts.add(
        QuizAttempt(
          id: id,
          questionId: questionId,
          isWrong: isWrong,
          wrongCount: wrongCount,
          correctCount: correctCount,
          lastReviewedAt: reviewedAt,
          sync: _parseBackupSyncMetadata(map, nowUtc),
        ),
      );
    }

    return ValidatedWorkspaceBackupV3(
      version: '3.0',
      activeSemesterId: activeSemesterId,
      semesters: semesters,
      semesterTimeSlots: semesterTimeSlots,
      subjects: subjects,
      scheduleSlots: scheduleSlots,
      taskEvents: taskEvents,
      courseNotes: courseNotes,
      quizQuestions: quizQuestions,
      quizAttempts: quizAttempts,
    );
  }

  static SyncMetadata _parseBackupSyncMetadata(
    Map<String, dynamic> map,
    DateTime fallbackUtc,
  ) {
    final created =
        DateTime.tryParse(map['created_at'] as String? ?? '')?.toUtc() ??
        fallbackUtc;
    final updated =
        DateTime.tryParse(map['updated_at'] as String? ?? '')?.toUtc() ??
        created;
    return SyncMetadata(
      createdAt: created,
      updatedAt: updated,
      syncStatus: SyncStatus.dirty,
    );
  }

  static List<int> _parseV3ActiveWeeks(dynamic raw, {required String label}) {
    dynamic decoded = raw;
    if (decoded is String) {
      try {
        decoded = jsonDecode(decoded);
      } on FormatException {
        _fail('$label.active_weeks 不是有效数组');
      }
    }
    if (decoded is! List) {
      _fail('$label.active_weeks 必须是整数数组');
    }
    final weeks = <int>[];
    final seen = <int>{};
    for (var i = 0; i < decoded.length; i++) {
      final w = _readInt(
        decoded[i],
        '$label.active_weeks[$i]',
        min: 1,
        max: 52,
      );
      if (seen.add(w)) {
        weeks.add(w);
      }
    }
    weeks.sort();
    return weeks;
  }

  static Map<String, String> _parseQuizOptions(dynamic raw, String label) {
    if (raw == null) return const {};
    dynamic decoded = raw;
    if (decoded is String) {
      if (decoded.trim().isEmpty) return const {};
      try {
        decoded = jsonDecode(decoded);
      } on FormatException {
        _fail('$label 不是有效的选项 JSON 对象');
      }
    }
    if (decoded is! Map) {
      _fail('$label 必须是键值映射对象');
    }
    if (decoded.length > 16) {
      _fail('$label 选项数量过多');
    }
    final result = <String, String>{};
    for (final entry in decoded.entries) {
      final k = _readString(entry.key, '$label.key', maxLength: 32, nonBlank: true);
      final v = _readString(
        entry.value?.toString() ?? '',
        '$label[$k]',
        maxLength: 2000,
      );
      result[k] = v;
    }
    return result;
  }

  static bool _readBool(
    dynamic value,
    String label, {
    required bool defaultValue,
  }) {
    if (value == null) return defaultValue;
    if (value is bool) return value;
    if (value is int && (value == 0 || value == 1)) return value == 1;
    _fail('$label 必须是布尔值或 0/1');
  }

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

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../models/workspace/workspace_models.dart';
import '../services/database_service.dart';
import '../services/notification_service.dart';

/// 课程聚合摘要：在「课程中心」与「课表详情直达条」中一次性呈现学习全景。
class SubjectSummary {
  const SubjectSummary({
    required this.subject,
    required this.slotCount,
    required this.pendingTaskCount,
    required this.noteCount,
    required this.quizCount,
    required this.wrongQuizCount,
  });

  final Subject subject;
  final int slotCount;
  final int pendingTaskCount;
  final int noteCount;
  final int quizCount;
  final int wrongQuizCount;
}

/// 工作台核心状态层：以当前活跃学期为作用域，管理课程实体、DDL/考试、Markdown 笔记与课程题库。
class WorkspaceProvider extends ChangeNotifier {
  WorkspaceProvider({
    DatabaseService? db,
    Future<void> Function(List<TaskEvent> tasks)? onScheduleTaskReminders,
  }) : _db = db ?? DatabaseService(),
       _onScheduleTaskReminders = onScheduleTaskReminders;

  final DatabaseService _db;
  final Future<void> Function(List<TaskEvent> tasks)? _onScheduleTaskReminders;

  String _semesterId = '';
  int _lastScheduleRevision = -1;
  int _refreshGeneration = 0;
  final Map<String, int> _detailGenerationBySubject = {};
  String? _lastScheduledTaskSignature;
  bool _loading = false;
  bool _disposed = false;
  String? _selectedSubjectId;

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  List<SubjectSummary> _subjects = const [];
  List<TaskEvent> _tasks = const [];
  List<CourseNote> _semesterNotes = const [];

  // 按需缓存当前打开课程的详细数据，避免切换时重复查询
  final Map<String, List<ScheduleSlot>> _slotsCache = {};
  final Map<String, List<CourseNote>> _notesCache = {};
  final Map<String, List<QuizQuestion>> _quizCache = {};
  final Map<String, List<QuizQuestion>> _wrongQuizCache = {};

  String get semesterId => _semesterId;
  bool get loading => _loading;
  String? get selectedSubjectId => _selectedSubjectId;
  List<SubjectSummary> get subjects => List.unmodifiable(_subjects);
  List<TaskEvent> get tasks => List.unmodifiable(_tasks);
  List<CourseNote> get semesterNotes => List.unmodifiable(_semesterNotes);

  List<TaskEvent> get pendingTasks =>
      _tasks.where((t) => !t.isDone).toList(growable: false);

  int get pendingTaskCount => _tasks.where((t) => !t.isDone).length;

  SubjectSummary? get selectedSubjectSummary {
    if (_selectedSubjectId == null) return null;
    for (final s in _subjects) {
      if (s.subject.id == _selectedSubjectId) return s;
    }
    return null;
  }

  SubjectSummary? findSummaryById(String? id) {
    if (id == null) return null;
    for (final s in _subjects) {
      if (s.subject.id == id) return s;
    }
    return null;
  }

  SubjectSummary? findSummaryByName(String name) {
    final trimmed = name.trim();
    for (final s in _subjects) {
      if (s.subject.name == trimmed) return s;
    }
    return null;
  }

  List<ScheduleSlot> slotsForSubject(String subjectId) =>
      List.unmodifiable(_slotsCache[subjectId] ?? const []);

  List<CourseNote> notesForSubject(String subjectId) =>
      List.unmodifiable(_notesCache[subjectId] ?? const []);

  List<QuizQuestion> questionsForSubject(
    String subjectId, {
    bool wrongOnly = false,
  }) => List.unmodifiable(
    (wrongOnly ? _wrongQuizCache[subjectId] : _quizCache[subjectId]) ??
        const [],
  );

  List<TaskEvent> tasksForSubject(String subjectId) => _tasks
      .where((t) => t.subjectId == subjectId)
      .toList(growable: false);

  /// 跟随 `ScheduleProvider` 的活跃学期与数据版本号异步刷新（避免 build 期内触发通知）。
  void syncFromSchedule(String semesterId, int scheduleRevision) {
    if (semesterId.isEmpty) return;
    if (semesterId == _semesterId &&
        scheduleRevision == _lastScheduleRevision) {
      return;
    }
    _semesterId = semesterId;
    _lastScheduleRevision = scheduleRevision;
    Future.microtask(refresh);
  }

  /// 直接切换目标学期并立即拉取数据（适用于测试或手动刷新）。
  Future<void> syncSemester(String semesterId, {bool force = false}) async {
    if (semesterId.isEmpty) return;
    if (!force && semesterId == _semesterId && _subjects.isNotEmpty) return;
    _semesterId = semesterId;
    await refresh();
  }

  Future<void> refresh() async {
    final targetSemId = _semesterId;
    if (targetSemId.isEmpty || _disposed) return;
    final gen = ++_refreshGeneration;
    _loading = true;
    _safeNotify();

    try {
      final rawSubjects = await _db.getSubjectsBySemester(targetSemId);
      if (_disposed || gen != _refreshGeneration || _semesterId != targetSemId) {
        return;
      }
      final statsMap = await _db.getSubjectStatsBySemester(targetSemId);
      if (_disposed || gen != _refreshGeneration || _semesterId != targetSemId) {
        return;
      }
      final tasks = await _db.getTaskEvents(semesterId: targetSemId);
      if (_disposed || gen != _refreshGeneration || _semesterId != targetSemId) {
        return;
      }
      final semesterNotes = await _db.getNotesBySemester(targetSemId);
      if (_disposed || gen != _refreshGeneration || _semesterId != targetSemId) {
        return;
      }

      _subjects = rawSubjects.map((subject) {
        final stats = statsMap[subject.id] ?? const <String, int>{};
        return SubjectSummary(
          subject: subject,
          slotCount: stats['slotCount'] ?? 0,
          pendingTaskCount: stats['pendingTaskCount'] ?? 0,
          noteCount: stats['noteCount'] ?? 0,
          quizCount: stats['quizCount'] ?? 0,
          wrongQuizCount: stats['wrongQuizCount'] ?? 0,
        );
      }).toList();
      _tasks = tasks;
      _semesterNotes = semesterNotes;

      if (_selectedSubjectId != null &&
          !_subjects.any((s) => s.subject.id == _selectedSubjectId)) {
        _selectedSubjectId =
            _subjects.isNotEmpty ? _subjects.first.subject.id : null;
      } else if (_selectedSubjectId == null && _subjects.isNotEmpty) {
        _selectedSubjectId = _subjects.first.subject.id;
      }

      if (_selectedSubjectId != null) {
        await loadSubjectDetail(_selectedSubjectId!, notify: false);
      }

      // 统一协调当前学期的 DDL / 考试本地提醒（覆盖手动增删改完成、切学期、云合并与导入，修复 P1-12）
      if (!_disposed && gen == _refreshGeneration && _semesterId == targetSemId) {
        await reconcileTaskReminders();
      }
    } finally {
      if (!_disposed && gen == _refreshGeneration) {
        _loading = false;
        _safeNotify();
      }
    }
  }

  /// 统一重算并同步当前学期未完成 DDL / 考试的本地提醒（变更完成/删除/改期/切换学期均会自动撤销旧提醒并重建）。
  Future<void> reconcileTaskReminders({bool force = false}) async {
    if (_disposed) return;
    final signature = _computeTaskReminderSignature(_semesterId, _tasks);
    if (!force && signature == _lastScheduledTaskSignature) return;
    _lastScheduledTaskSignature = signature;

    final customScheduler = _onScheduleTaskReminders;
    if (customScheduler != null) {
      await customScheduler(List<TaskEvent>.unmodifiable(_tasks));
      return;
    }
    if (!NotificationService.isSupportedPlatform ||
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    try {
      await NotificationService().scheduleTaskReminders(
        tasks: _tasks,
        maxPendingNotifications: NotificationService.defaultTaskPendingLimit,
      );
    } catch (e) {
      debugPrint('DDL/考试提醒同步失败: $e');
    }
  }

  static String _computeTaskReminderSignature(
    String semesterId,
    List<TaskEvent> tasks,
  ) {
    final parts = tasks
        .map(
          (t) =>
              '${t.id}|${t.isDone}|${t.dueAt.toUtc().millisecondsSinceEpoch}|'
              '${t.reminderMinutesBefore}|${t.title}|${t.location}|${t.note}',
        )
        .toList()
      ..sort();
    return '$semesterId::${parts.join(';;')}';
  }

  void selectSubject(String? subjectId) {
    if (subjectId == _selectedSubjectId || _disposed) return;
    _selectedSubjectId = subjectId;
    _safeNotify();
    if (subjectId != null) {
      loadSubjectDetail(subjectId);
    }
  }

  Future<void> loadSubjectDetail(
    String subjectId, {
    bool notify = true,
  }) async {
    if (_disposed) return;
    final detailGen = (_detailGenerationBySubject[subjectId] ?? 0) + 1;
    _detailGenerationBySubject[subjectId] = detailGen;
    final results = await Future.wait([
      _db.getScheduleSlotsBySubject(subjectId),
      _db.getNotesBySubject(subjectId),
      _db.getQuizQuestionsBySubject(subjectId),
      _db.getQuizQuestionsBySubject(subjectId, wrongOnly: true),
    ]);
    if (_disposed || _detailGenerationBySubject[subjectId] != detailGen) return;
    _slotsCache[subjectId] = results[0] as List<ScheduleSlot>;
    _notesCache[subjectId] = results[1] as List<CourseNote>;
    _quizCache[subjectId] = results[2] as List<QuizQuestion>;
    _wrongQuizCache[subjectId] = results[3] as List<QuizQuestion>;
    if (notify) _safeNotify();
  }

  // ============ 课程实体 ============

  Future<Subject> createSubject({
    required String name,
    String teacher = '',
    int colorValue = 0xFFC6613F,
    String note = '',
  }) async {
    final targetSemId = _semesterId;
    final subject = Subject(
      semesterId: targetSemId,
      name: name.trim(),
      teacher: teacher.trim(),
      colorValue: colorValue,
      note: note.trim(),
    );
    await _db.upsertSubject(subject);
    if (_semesterId == targetSemId) {
      _selectedSubjectId = subject.id;
    }
    await refresh();
    return subject;
  }

  Future<void> updateSubject(Subject subject) async {
    final prevSelected = _selectedSubjectId;
    await _db.upsertSubject(subject);
    await refresh();
    if (prevSelected == null && _selectedSubjectId != null) {
      _selectedSubjectId = null;
      _safeNotify();
    }
  }

  Future<void> deleteSubject(String subjectId) async {
    await _db.softDeleteSubject(subjectId);
    _slotsCache.remove(subjectId);
    _notesCache.remove(subjectId);
    _quizCache.remove(subjectId);
    _wrongQuizCache.remove(subjectId);
    final shouldReturnToHub =
        _selectedSubjectId == null || _selectedSubjectId == subjectId;
    if (_selectedSubjectId == subjectId) {
      _selectedSubjectId = null;
    }
    await refresh();
    if (shouldReturnToHub && _selectedSubjectId != null) {
      _selectedSubjectId = null;
      _safeNotify();
    }
  }

  // ============ DDL & 考试 ============

  Future<void> saveTaskEvent(TaskEvent event) async {
    await _db.upsertTaskEvent(event);
    await refresh();
  }

  Future<void> toggleTaskDone(TaskEvent event) async {
    await _db.upsertTaskEvent(event.copyWith(isDone: !event.isDone));
    await refresh();
  }

  Future<void> deleteTaskEvent(String id) async {
    await _db.softDeleteTaskEvent(id);
    await refresh();
  }

  // ============ Markdown 速记 ============

  Future<void> saveNote(CourseNote note) async {
    await _db.upsertCourseNote(note);
    await loadSubjectDetail(note.subjectId, notify: false);
    await refresh();
  }

  Future<void> togglePinNote(CourseNote note) async {
    await _db.upsertCourseNote(note.copyWith(isPinned: !note.isPinned));
    await loadSubjectDetail(note.subjectId);
  }

  Future<void> deleteNote(String subjectId, String noteId) async {
    await _db.softDeleteCourseNote(noteId);
    await loadSubjectDetail(subjectId, notify: false);
    await refresh();
  }

  // ============ 课程题库与错题本 ============

  Future<void> addQuizQuestion(QuizQuestion question) async {
    await _db.insertQuizQuestions([question]);
    await loadSubjectDetail(question.subjectId, notify: false);
    await refresh();
  }

  Future<void> addQuizQuestions(
    String subjectId,
    List<QuizQuestion> questions,
  ) async {
    if (questions.isEmpty) return;
    await _db.insertQuizQuestions(questions);
    await loadSubjectDetail(subjectId, notify: false);
    await refresh();
  }

  /// 支持导入标准 JSON 数组或 `{"questions": [...]}`（兼容你之前 `history_quiz_app` 的题库格式！）。
  Future<int> importQuizJson({
    required String subjectId,
    required String jsonSource,
  }) async {
    final decoded = jsonDecode(jsonSource);
    final List<dynamic> rawList;
    if (decoded is List) {
      rawList = decoded;
    } else if (decoded is Map && decoded['questions'] is List) {
      rawList = decoded['questions'] as List<dynamic>;
    } else {
      throw const FormatException('题库 JSON 需为数组或包含 questions 数组的对象');
    }

    const uuid = Uuid();
    final questions = <QuizQuestion>[];
    for (final item in rawList) {
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);
      final stem = (map['stem'] ?? map['question'] ?? '').toString().trim();
      final answer = (map['answer'] ?? '').toString().trim();
      if (stem.isEmpty || answer.isEmpty) continue;

      final rawOpts = map['options'];
      final options = <String, String>{};
      if (rawOpts is Map) {
        rawOpts.forEach((k, v) {
          options[k.toString().trim()] = (v ?? '').toString().trim();
        });
      }
      final kindRaw = (map['kind'] ?? map['type'] ?? '').toString().trim();
      final kind = kindRaw.isEmpty
          ? (options.isEmpty
                ? QuizQuestionKind.flashcard
                : (answer.length > 1
                      ? QuizQuestionKind.multi
                      : QuizQuestionKind.single))
          : QuizQuestionKind.fromValue(kindRaw);

      questions.add(
        QuizQuestion(
          id: uuid.v4(),
          subjectId: subjectId,
          chapter: (map['chapter'] ?? '未分章').toString().trim().isEmpty
              ? '未分章'
              : (map['chapter'] ?? '未分章').toString().trim(),
          kind: kind,
          stem: stem,
          options: options,
          answer: answer,
          explanation: (map['explanation'] ?? '').toString().trim(),
        ),
      );
    }

    if (questions.isEmpty) {
      throw const FormatException('未解析出任何有效题目（每题至少需包含 stem 和 answer）');
    }

    await _db.insertQuizQuestions(questions);
    await loadSubjectDetail(subjectId, notify: false);
    await refresh();
    return questions.length;
  }

  Future<void> recordQuizResult({
    required String subjectId,
    required String questionId,
    required bool correct,
  }) async {
    await _db.recordQuizAttempt(questionId: questionId, correct: correct);
    await loadSubjectDetail(subjectId, notify: false);
    await refresh();
  }
}

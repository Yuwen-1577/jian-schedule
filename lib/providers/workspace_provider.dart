import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/workspace/workspace_models.dart';
import '../services/database_service.dart';
import '../services/notification_service.dart';
import '../services/quiz_import_parser.dart';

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

  SubjectSummary copyWith({
    Subject? subject,
    int? slotCount,
    int? pendingTaskCount,
    int? noteCount,
    int? quizCount,
    int? wrongQuizCount,
  }) {
    return SubjectSummary(
      subject: subject ?? this.subject,
      slotCount: slotCount ?? this.slotCount,
      pendingTaskCount: pendingTaskCount ?? this.pendingTaskCount,
      noteCount: noteCount ?? this.noteCount,
      quizCount: quizCount ?? this.quizCount,
      wrongQuizCount: wrongQuizCount ?? this.wrongQuizCount,
    );
  }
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
  bool _pendingSyncRefresh = false;
  final Map<String, int> _detailGenerationBySubject = {};
  final Map<String, int> _notesGenerationBySubject = {};
  final Map<String, int> _quizGenerationBySubject = {};
  String? _lastScheduledTaskSignature;
  Future<void>? _taskReminderQueue;
  int _taskReminderToken = 0;
  bool _loading = false;
  bool _disposed = false;
  String? _loadError;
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
  List<QuizQuestion> _semesterQuestions = const [];

  // 按需缓存当前打开课程的详细数据，避免切换时重复查询
  final Map<String, List<ScheduleSlot>> _slotsCache = {};
  final Map<String, List<CourseNote>> _notesCache = {};
  final Map<String, List<QuizQuestion>> _quizCache = {};
  final Map<String, List<QuizQuestion>> _wrongQuizCache = {};
  final Map<String, Map<String, QuizAttempt>> _attemptsCache = {};

  String get semesterId => _semesterId;
  bool get loading => _loading;
  String? get loadError => _loadError;
  String? get selectedSubjectId => _selectedSubjectId;
  List<SubjectSummary> get subjects => List.unmodifiable(_subjects);
  List<TaskEvent> get tasks => List.unmodifiable(_tasks);
  List<CourseNote> get semesterNotes => List.unmodifiable(_semesterNotes);
  List<QuizQuestion> get semesterQuestions =>
      List.unmodifiable(_semesterQuestions);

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

  Map<String, QuizAttempt> attemptsForSubject(String subjectId) =>
      Map.unmodifiable(_attemptsCache[subjectId] ?? const {});

  /// 计算指定课程当前「待复习（含错题 + 间隔重复到期）」的题目数量。
  int dueReviewCountForSubject(String subjectId, [DateTime? clock]) {
    final questions = _quizCache[subjectId];
    if (questions == null || questions.isEmpty) {
      return (_wrongQuizCache[subjectId] ?? const []).length;
    }
    final attempts = _attemptsCache[subjectId] ?? const {};
    final now = (clock ?? DateTime.now()).toUtc();
    var count = 0;
    for (final q in questions) {
      final a = attempts[q.id];
      if (a != null && a.isDueForReview(now)) {
        count++;
      }
    }
    return count;
  }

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
    _pendingSyncRefresh = true;
    Future.microtask(() {
      if (_disposed || !_pendingSyncRefresh) return;
      _pendingSyncRefresh = false;
      refresh();
    });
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
    _pendingSyncRefresh = false;
    final gen = ++_refreshGeneration;
    _loading = true;
    _loadError = null;
    // 严禁在数据库返回前清空现有缓存，避免 UI 出现瞬间空态闪烁；
    // 待新快照完整拉取后再一次性原子替换。
    _safeNotify();

    try {
      // 单连接 sqflite 串行执行避免 txnSynchronized 锁排队与 10s 锁告警定时器。
      final rawSubjects = await _db.getSubjectsBySemester(targetSemId);
      final statsMap = await _db.getSubjectStatsBySemester(targetSemId);
      final tasks = await _db.getTaskEvents(semesterId: targetSemId);
      final semesterNotes = await _db.getNotesBySemester(targetSemId);
      final semesterQuestions = await _db.getQuizQuestionsBySemester(
        targetSemId,
      );
      // DATA-15：预热整学期作答记录，保证未选中科目的 dueReviewCountForSubject 准确返回待复习数
      final semesterAttemptsBySubject = await _db.getQuizAttemptsBySemester(
        targetSemId,
      );
      if (_disposed || gen != _refreshGeneration || _semesterId != targetSemId) {
        return;
      }

      final nextSubjects = rawSubjects.map((subject) {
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

      // 尊重桌面「全部课程」总览态（_selectedSubjectId == null 时绝不强行劫持到首门课程）；
      // 仅当已选中课程在新学期中已不存在时回退为 null。
      String? resolveSelectedId() {
        final current = _selectedSubjectId;
        if (current != null &&
            nextSubjects.any((s) => s.subject.id == current)) {
          return current;
        }
        return null;
      }

      var preloadSubjectId = resolveSelectedId();
      ({
        List<ScheduleSlot> slots,
        List<CourseNote> notes,
        List<QuizQuestion> quizzes,
        List<QuizQuestion> wrongQuizzes,
        Map<String, QuizAttempt> attempts,
      })? preloadedDetail;

      if (preloadSubjectId != null) {
        preloadedDetail = await _fetchSubjectDetailData(preloadSubjectId);
        if (_disposed ||
            gen != _refreshGeneration ||
            _semesterId != targetSemId) {
          return;
        }
        // 若等待期间用户切换了选中课程，补拉最新选中课程避免丢弃详情
        final latestSelected = resolveSelectedId();
        if (latestSelected != preloadSubjectId) {
          preloadSubjectId = latestSelected;
          preloadedDetail = latestSelected != null
              ? await _fetchSubjectDetailData(latestSelected)
              : null;
          if (_disposed ||
              gen != _refreshGeneration ||
              _semesterId != targetSemId) {
            return;
          }
        }
      }

      // 原子提交最新学期快照与缓存（递增所有旧详情世代防止滞后请求回写旧数据）
      _subjects = nextSubjects;
      _tasks = tasks;
      _semesterNotes = semesterNotes;
      _semesterQuestions = semesterQuestions;
      _selectedSubjectId = preloadSubjectId;

      for (final key in _detailGenerationBySubject.keys.toList()) {
        _detailGenerationBySubject[key] =
            (_detailGenerationBySubject[key] ?? 0) + 1;
      }
      for (final key in _notesGenerationBySubject.keys.toList()) {
        _notesGenerationBySubject[key] =
            (_notesGenerationBySubject[key] ?? 0) + 1;
      }
      for (final key in _quizGenerationBySubject.keys.toList()) {
        _quizGenerationBySubject[key] =
            (_quizGenerationBySubject[key] ?? 0) + 1;
      }

      _slotsCache.clear();
      _notesCache.clear();
      _quizCache.clear();
      _wrongQuizCache.clear();
      _attemptsCache.clear();
      for (final note in semesterNotes) {
        (_notesCache[note.subjectId] ??= <CourseNote>[]).add(note);
      }
      for (final q in semesterQuestions) {
        (_quizCache[q.subjectId] ??= <QuizQuestion>[]).add(q);
      }
      for (final entry in semesterAttemptsBySubject.entries) {
        _attemptsCache[entry.key] = entry.value;
        final qs = _quizCache[entry.key];
        if (qs != null) {
          _wrongQuizCache[entry.key] = qs
              .where((q) => entry.value[q.id]?.isWrong == true)
              .toList();
        }
      }
      if (preloadSubjectId != null && preloadedDetail != null) {
        _slotsCache[preloadSubjectId] = preloadedDetail.slots;
        _notesCache[preloadSubjectId] = preloadedDetail.notes;
        _quizCache[preloadSubjectId] = preloadedDetail.quizzes;
        _wrongQuizCache[preloadSubjectId] = preloadedDetail.wrongQuizzes;
        _attemptsCache[preloadSubjectId] = preloadedDetail.attempts;
      }

      // 统一协调当前学期的 DDL / 考试本地提醒（覆盖手动增删改完成、切学期、云合并与导入，修复 P1-12）
      if (!_disposed &&
          gen == _refreshGeneration &&
          _semesterId == targetSemId) {
        await reconcileTaskReminders();
      }
      _loadError = null;
    } catch (e, st) {
      debugPrint('WorkspaceProvider.refresh failed: $e\n$st');
      if (!_disposed && gen == _refreshGeneration) {
        _loadError = '工作台数据加载失败：$e';
      }
    } finally {
      if (!_disposed && gen == _refreshGeneration) {
        _loading = false;
        _safeNotify();
      }
    }
  }

  /// 统一重算并同步当前学期未完成 DDL / 考试的本地提醒（串行化防并发交错，覆盖增删改完成、切学期、云合并与导入，DATA-15/SYS-01）。
  Future<void> reconcileTaskReminders({bool force = false}) {
    final prev = _taskReminderQueue;
    final token = ++_taskReminderToken;
    final current = () async {
      if (prev != null) {
        try {
          await prev;
        } catch (_) {}
      }
      try {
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
            (!kReleaseMode &&
                Platform.environment.containsKey('FLUTTER_TEST'))) {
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
      } finally {
        if (_taskReminderToken == token) {
          _taskReminderQueue = null;
        }
      }
    }();
    if (_taskReminderToken == token) {
      _taskReminderQueue = current;
    }
    return current;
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

  Future<
    ({
      List<ScheduleSlot> slots,
      List<CourseNote> notes,
      List<QuizQuestion> quizzes,
      List<QuizQuestion> wrongQuizzes,
      Map<String, QuizAttempt> attempts,
    })
  >
  _fetchSubjectDetailData(String subjectId) async {
    final slots = await _db.getScheduleSlotsBySubject(subjectId);
    final notes = await _db.getNotesBySubject(subjectId);
    final quizzes = await _db.getQuizQuestionsBySubject(subjectId);
    final wrongQuizzes = await _db.getQuizQuestionsBySubject(
      subjectId,
      wrongOnly: true,
    );
    final attempts = await _db.getQuizAttemptsBySubject(subjectId);
    return (
      slots: slots,
      notes: notes,
      quizzes: quizzes,
      wrongQuizzes: wrongQuizzes,
      attempts: attempts,
    );
  }

  Future<void> loadSubjectDetail(
    String subjectId, {
    bool notify = true,
  }) async {
    if (_disposed) return;
    final detailGen = (_detailGenerationBySubject[subjectId] ?? 0) + 1;
    _detailGenerationBySubject[subjectId] = detailGen;
    final notesGen = _notesGenerationBySubject[subjectId] ?? 0;
    final quizGen = _quizGenerationBySubject[subjectId] ?? 0;
    try {
      final data = await _fetchSubjectDetailData(subjectId);
      if (_disposed || _detailGenerationBySubject[subjectId] != detailGen) {
        return;
      }
      _slotsCache[subjectId] = data.slots;
      if ((_notesGenerationBySubject[subjectId] ?? 0) == notesGen) {
        _notesCache[subjectId] = data.notes;
      }
      if ((_quizGenerationBySubject[subjectId] ?? 0) == quizGen) {
        _quizCache[subjectId] = data.quizzes;
        _wrongQuizCache[subjectId] = data.wrongQuizzes;
        _attemptsCache[subjectId] = data.attempts;
      }
      _loadError = null;
      if (notify) _safeNotify();
    } catch (e, st) {
      debugPrint(
        'WorkspaceProvider.loadSubjectDetail($subjectId) failed: $e\n$st',
      );
      if (!_disposed && _detailGenerationBySubject[subjectId] == detailGen) {
        _loadError = '课程详情加载失败：$e';
        _safeNotify();
      }
    }
  }

  /// 仅增量刷新单门课程的速记缓存、学期速记列表与课程摘要计数，保留其他课程缓存零闪烁。
  Future<void> _refreshNotesForSubject(String subjectId) async {
    if (_disposed) return;
    final subjectIndex = _subjects.indexWhere((s) => s.subject.id == subjectId);
    if (subjectIndex == -1) {
      if (_semesterId.isNotEmpty) {
        await refresh();
      } else {
        await loadSubjectDetail(subjectId);
      }
      return;
    }

    final targetSemId = _semesterId;
    final refreshGen = _refreshGeneration;
    final notesGen = (_notesGenerationBySubject[subjectId] ?? 0) + 1;
    _notesGenerationBySubject[subjectId] = notesGen;
    try {
      final notes = await _db.getNotesBySubject(subjectId);
      if (_disposed ||
          _semesterId != targetSemId ||
          _refreshGeneration != refreshGen ||
          _notesGenerationBySubject[subjectId] != notesGen) {
        return;
      }
      _notesCache[subjectId] = notes;
      final updatedSemesterNotes = <CourseNote>[
        for (final existing in _semesterNotes)
          if (existing.subjectId != subjectId) existing,
        ...notes,
      ]..sort((a, b) {
        if (a.isPinned != b.isPinned) {
          return a.isPinned ? -1 : 1;
        }
        return b.sync.updatedAt.compareTo(a.sync.updatedAt);
      });
      _semesterNotes = updatedSemesterNotes;

      final currentIdx = _subjects.indexWhere((s) => s.subject.id == subjectId);
      if (currentIdx != -1) {
        final updatedSubjects = List<SubjectSummary>.from(_subjects);
        updatedSubjects[currentIdx] = updatedSubjects[currentIdx].copyWith(
          noteCount: notes.length,
        );
        _subjects = updatedSubjects;
      }
      _loadError = null;
      _safeNotify();
    } catch (e, st) {
      debugPrint(
        'WorkspaceProvider._refreshNotesForSubject($subjectId) failed: $e\n$st',
      );
      if (!_disposed && _notesGenerationBySubject[subjectId] == notesGen) {
        _loadError = '笔记列表刷新失败：$e';
        _safeNotify();
      }
    }
  }

  /// 仅增量刷新单门课程的题库/错题缓存、学期题库列表与课程摘要计数，保留其他课程缓存零闪烁。
  Future<void> _refreshQuizForSubject(
    String subjectId, {
    bool questionsChanged = true,
  }) async {
    if (_disposed) return;
    final subjectIndex = _subjects.indexWhere((s) => s.subject.id == subjectId);
    if (subjectIndex == -1) {
      if (_semesterId.isNotEmpty) {
        await refresh();
      } else {
        await loadSubjectDetail(subjectId);
      }
      return;
    }

    final targetSemId = _semesterId;
    final refreshGen = _refreshGeneration;
    final quizGen = (_quizGenerationBySubject[subjectId] ?? 0) + 1;
    _quizGenerationBySubject[subjectId] = quizGen;
    final needAllQuestions =
        questionsChanged || !_quizCache.containsKey(subjectId);

    try {
      final List<QuizQuestion>? allQuestions;
      final List<QuizQuestion> wrongQuestions;
      final Map<String, QuizAttempt> attempts;
      if (needAllQuestions) {
        allQuestions = await _db.getQuizQuestionsBySubject(subjectId);
        wrongQuestions = await _db.getQuizQuestionsBySubject(
          subjectId,
          wrongOnly: true,
        );
        attempts = await _db.getQuizAttemptsBySubject(subjectId);
      } else {
        allQuestions = null;
        wrongQuestions = await _db.getQuizQuestionsBySubject(
          subjectId,
          wrongOnly: true,
        );
        attempts = await _db.getQuizAttemptsBySubject(subjectId);
      }

      if (_disposed ||
          _semesterId != targetSemId ||
          _refreshGeneration != refreshGen ||
          _quizGenerationBySubject[subjectId] != quizGen) {
        return;
      }

      if (allQuestions != null) {
        _quizCache[subjectId] = allQuestions;
        if (questionsChanged) {
          final subjectNameById = {
            for (final s in _subjects) s.subject.id: s.subject.name,
          };
          final updatedSemesterQuestions = <QuizQuestion>[
            for (final existing in _semesterQuestions)
              if (existing.subjectId != subjectId) existing,
            ...allQuestions,
          ]..sort((a, b) {
            final bySubject = (subjectNameById[a.subjectId] ?? '').compareTo(
              subjectNameById[b.subjectId] ?? '',
            );
            if (bySubject != 0) return bySubject;
            final byChapter = a.chapter.compareTo(b.chapter);
            if (byChapter != 0) return byChapter;
            return a.sync.createdAt.compareTo(b.sync.createdAt);
          });
          _semesterQuestions = updatedSemesterQuestions;
        }
      }
      _wrongQuizCache[subjectId] = wrongQuestions;
      _attemptsCache[subjectId] = attempts;

      final currentIdx = _subjects.indexWhere((s) => s.subject.id == subjectId);
      if (currentIdx != -1) {
        final prev = _subjects[currentIdx];
        final updatedSubjects = List<SubjectSummary>.from(_subjects);
        updatedSubjects[currentIdx] = prev.copyWith(
          quizCount: allQuestions?.length ?? prev.quizCount,
          wrongQuizCount: wrongQuestions.length,
        );
        _subjects = updatedSubjects;
      }
      _loadError = null;
      _safeNotify();
    } catch (e, st) {
      debugPrint(
        'WorkspaceProvider._refreshQuizForSubject($subjectId) failed: $e\n$st',
      );
      if (!_disposed && _quizGenerationBySubject[subjectId] == quizGen) {
        _loadError = '题库数据刷新失败：$e';
        _safeNotify();
      }
    }
  }

  /// 仅刷新当前学期的 DDL/考试任务列表、各科待办计数与本地提醒，不清空课程详情缓存。
  Future<void> _refreshTasks() async {
    final targetSemId = _semesterId;
    if (targetSemId.isEmpty || _disposed) return;
    final refreshGen = _refreshGeneration;
    try {
      final tasks = await _db.getTaskEvents(semesterId: targetSemId);
      if (_disposed ||
          _semesterId != targetSemId ||
          _refreshGeneration != refreshGen) {
        return;
      }
      _tasks = tasks;
      final pendingBySubject = <String, int>{};
      for (final task in tasks) {
        if (!task.isDone && task.subjectId != null) {
          pendingBySubject[task.subjectId!] =
              (pendingBySubject[task.subjectId!] ?? 0) + 1;
        }
      }
      _subjects = _subjects
          .map(
            (s) => s.copyWith(
              pendingTaskCount: pendingBySubject[s.subject.id] ?? 0,
            ),
          )
          .toList();
      await reconcileTaskReminders();
      if (_disposed ||
          _semesterId != targetSemId ||
          _refreshGeneration != refreshGen) {
        return;
      }
      _loadError = null;
      _safeNotify();
    } catch (e, st) {
      debugPrint('WorkspaceProvider._refreshTasks failed: $e\n$st');
      if (!_disposed && _refreshGeneration == refreshGen) {
        _loadError = '待办数据刷新失败：$e';
        _safeNotify();
      }
    }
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
    await _db.upsertSubject(subject);
    await refresh();
  }

  Future<void> deleteSubject(String subjectId) async {
    await _db.softDeleteSubject(subjectId);
    _slotsCache.remove(subjectId);
    _notesCache.remove(subjectId);
    _quizCache.remove(subjectId);
    _wrongQuizCache.remove(subjectId);
    if (_selectedSubjectId == subjectId) {
      _selectedSubjectId = null;
    }
    await refresh();
  }

  // ============ DDL & 考试 ============

  Future<void> saveTaskEvent(TaskEvent event) async {
    await _db.upsertTaskEvent(event);
    await _refreshTasks();
  }

  Future<void> toggleTaskDone(TaskEvent event) async {
    await _db.upsertTaskEvent(event.copyWith(isDone: !event.isDone));
    await _refreshTasks();
  }

  Future<void> deleteTaskEvent(String id) async {
    await _db.softDeleteTaskEvent(id);
    await _refreshTasks();
  }

  // ============ Markdown 速记 ============

  Future<void> saveNote(CourseNote note) async {
    await _db.upsertCourseNote(note);
    await _refreshNotesForSubject(note.subjectId);
  }

  Future<void> togglePinNote(CourseNote note) async {
    await _db.upsertCourseNote(note.copyWith(isPinned: !note.isPinned));
    await _refreshNotesForSubject(note.subjectId);
  }

  Future<void> deleteNote(String subjectId, String noteId) async {
    await _db.softDeleteCourseNote(noteId);
    await _refreshNotesForSubject(subjectId);
  }

  // ============ 课程题库与错题本 ============

  Future<void> addQuizQuestion(QuizQuestion question) async {
    await _db.insertQuizQuestions([question]);
    await _refreshQuizForSubject(question.subjectId);
  }

  Future<void> saveQuizQuestion(QuizQuestion question) async {
    await _db.upsertQuizQuestion(question);
    await _refreshQuizForSubject(question.subjectId);
  }

  Future<void> deleteQuizQuestion(String subjectId, String questionId) async {
    await _db.softDeleteQuizQuestion(questionId);
    await _refreshQuizForSubject(subjectId);
  }

  Future<void> addQuizQuestions(
    String subjectId,
    List<QuizQuestion> questions,
  ) async {
    if (questions.isEmpty) return;
    await _db.insertQuizQuestions(questions);
    await _refreshQuizForSubject(subjectId);
  }

  /// 支持导入标准 JSON 数组或 `{"questions": [...]}`（兼容历史/Java 刷题 JSON 格式）。
  Future<int> importQuizJson({
    required String subjectId,
    required String jsonSource,
  }) async {
    final questions = QuizImportParser.parseJson(
      subjectId: subjectId,
      jsonSource: jsonSource,
    );
    await _db.insertQuizQuestions(questions);
    await _refreshQuizForSubject(subjectId);
    return questions.length;
  }

  /// 支持导入制表符分隔（TSV）题库文本（自动识别表头、闪卡 2–4 列与客观题 5+ 列）。
  Future<int> importQuizTsv({
    required String subjectId,
    required String tsvSource,
  }) async {
    final questions = QuizImportParser.parseTsv(
      subjectId: subjectId,
      tsvSource: tsvSource,
    );
    await _db.insertQuizQuestions(questions);
    await _refreshQuizForSubject(subjectId);
    return questions.length;
  }

  /// 自动识别 JSON 或 TSV 格式并批量导入题库。
  Future<int> importQuizText({
    required String subjectId,
    required String rawSource,
  }) async {
    final questions = QuizImportParser.parseAuto(
      subjectId: subjectId,
      rawSource: rawSource,
    );
    await _db.insertQuizQuestions(questions);
    await _refreshQuizForSubject(subjectId);
    return questions.length;
  }

  Future<void> recordQuizResult({
    required String subjectId,
    required String questionId,
    required bool correct,
  }) async {
    await _db.recordQuizAttempt(questionId: questionId, correct: correct);
    await _refreshQuizForSubject(subjectId, questionsChanged: false);
  }
}

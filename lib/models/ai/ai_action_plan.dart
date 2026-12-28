import 'package:flutter/foundation.dart';

import '../../models/workspace/workspace_models.dart';

/// 全局 AI 入口支持的 5 大核心跨模块工作流及通用规划模式。
enum AiWorkflowKind {
  syllabusInit('syllabus_init', '课程大纲初始化与出题'),
  noticeScheduleDdl('notice_schedule_ddl', '通知调课与 DDL/考试提取'),
  notesToQuiz('notes_to_quiz', '课件/笔记转速记与刷题'),
  timetableImport('timetable_import', '课表识别与批量建表'),
  wrongQuizReview('wrong_quiz_review', '错题复盘与考前复习计划'),
  general('general', '智能跨模块编排');

  const AiWorkflowKind(this.value, this.label);

  final String value;
  final String label;

  static AiWorkflowKind fromValue(String raw) {
    final normalized = raw.trim().toLowerCase();
    for (final kind in values) {
      if (kind.value == normalized) return kind;
    }
    return AiWorkflowKind.general;
  }
}

/// 导入目标学期策略（课表导入等场景支持“合并到当前学期”或“新建课表集”）。
enum AiTargetSemesterMode { activeSemester, createNewSemester }

/// 模糊匹配候选科目。
class AiSubjectCandidate {
  const AiSubjectCandidate({
    required this.subjectId,
    required this.name,
    this.teacher = '',
    required this.colorValue,
    required this.score,
  });

  final String subjectId;
  final String name;
  final String teacher;
  final int colorValue;
  final double score;

  Map<String, dynamic> toJson() => {
    'subjectId': subjectId,
    'name': name,
    'teacher': teacher,
    'colorValue': colorValue,
    'score': score,
  };

  factory AiSubjectCandidate.fromJson(Map<String, dynamic> json) {
    return AiSubjectCandidate(
      subjectId: (json['subjectId'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      teacher: (json['teacher'] ?? '').toString(),
      colorValue: _asInt(json['colorValue'], 0xFFC6613F),
      score: _asDouble(json['score'], 0.0),
    );
  }
}

/// 单个提取出的课程名称到当前学期 `Subject` 的消歧结果。
class AiSubjectResolution {
  AiSubjectResolution({
    required this.key,
    required this.proposedName,
    this.proposedTeacher = '',
    required this.proposedColorValue,
    this.proposedNote = '',
    required this.assignedSubjectId,
    this.matchedSubjectId,
    this.matchedSubjectName,
    this.confidence = 0.0,
    this.candidates = const [],
    this.isAmbiguous = false,
    this.createNew = true,
    this.userConfirmed = false,
  });

  /// 规划内用来关联槽位/任务/笔记/题目的逻辑键（如规范化课名）。
  final String key;
  final String proposedName;
  final String proposedTeacher;
  final int proposedColorValue;
  final String proposedNote;

  /// 实际将要写入/关联的 Subject UUID（新建时为预生成的 UUID v4，复用时为已有科目 ID）。
  String assignedSubjectId;
  String? matchedSubjectId;
  String? matchedSubjectName;
  final double confidence;
  final List<AiSubjectCandidate> candidates;
  bool isAmbiguous;
  bool createNew;
  bool userConfirmed;

  bool get needsDisambiguation => isAmbiguous && !userConfirmed;

  String get displayTargetName =>
      createNew ? proposedName : (matchedSubjectName ?? proposedName);

  Map<String, dynamic> toJson() => {
    'key': key,
    'proposedName': proposedName,
    'proposedTeacher': proposedTeacher,
    'proposedColorValue': proposedColorValue,
    'proposedNote': proposedNote,
    'assignedSubjectId': assignedSubjectId,
    'matchedSubjectId': matchedSubjectId,
    'matchedSubjectName': matchedSubjectName,
    'confidence': confidence,
    'candidates': candidates.map((c) => c.toJson()).toList(),
    'isAmbiguous': isAmbiguous,
    'createNew': createNew,
    'userConfirmed': userConfirmed,
  };

  factory AiSubjectResolution.fromJson(Map<String, dynamic> json) {
    final rawCandidates = json['candidates'];
    final candidates = <AiSubjectCandidate>[
      if (rawCandidates is List)
        for (final item in rawCandidates)
          if (item is Map)
            AiSubjectCandidate.fromJson(Map<String, dynamic>.from(item)),
    ];
    return AiSubjectResolution(
      key: (json['key'] ?? '').toString(),
      proposedName: (json['proposedName'] ?? '').toString(),
      proposedTeacher: (json['proposedTeacher'] ?? '').toString(),
      proposedColorValue: _asInt(json['proposedColorValue'], 0xFFC6613F),
      proposedNote: (json['proposedNote'] ?? '').toString(),
      assignedSubjectId: (json['assignedSubjectId'] ?? '').toString(),
      matchedSubjectId: json['matchedSubjectId'] as String?,
      matchedSubjectName: json['matchedSubjectName'] as String?,
      confidence: _asDouble(json['confidence'], 0.0),
      candidates: candidates,
      isAmbiguous: json['isAmbiguous'] == true,
      createNew: json['createNew'] != false,
      userConfirmed: json['userConfirmed'] == true,
    );
  }
}

/// 待确认的科目新建或备注更新操作。
class StagedSubjectOp {
  StagedSubjectOp({
    required this.id,
    required this.resolutionKey,
    required this.subjectId,
    required this.semesterId,
    required this.name,
    this.teacher = '',
    required this.colorValue,
    this.note = '',
    required this.isNew,
    this.selected = true,
    this.validationWarning,
    this.sourceFile,
  });

  final String id;
  final String resolutionKey;
  String subjectId;
  final String semesterId;
  String name;
  String teacher;
  int colorValue;
  String note;
  bool isNew;
  bool selected;
  String? validationWarning;
  final String? sourceFile;

  bool get isValid => validationWarning == null;

  Map<String, dynamic> toJson() => {
    'id': id,
    'resolutionKey': resolutionKey,
    'subjectId': subjectId,
    'semesterId': semesterId,
    'name': name,
    'teacher': teacher,
    'colorValue': colorValue,
    'note': note,
    'isNew': isNew,
    'selected': selected,
    'validationWarning': validationWarning,
    'sourceFile': sourceFile,
  };

  factory StagedSubjectOp.fromJson(Map<String, dynamic> json) {
    return StagedSubjectOp(
      id: (json['id'] ?? '').toString(),
      resolutionKey: (json['resolutionKey'] ?? '').toString(),
      subjectId: (json['subjectId'] ?? '').toString(),
      semesterId: (json['semesterId'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      teacher: (json['teacher'] ?? '').toString(),
      colorValue: _asInt(json['colorValue'], 0xFFC6613F),
      note: (json['note'] ?? '').toString(),
      isNew: json['isNew'] != false,
      selected: json['selected'] != false,
      validationWarning: json['validationWarning'] as String?,
      sourceFile: json['sourceFile'] as String?,
    );
  }
}

/// 待确认的排课新增或调课拆分操作。
class StagedScheduleSlotOp {
  StagedScheduleSlotOp({
    required this.id,
    required this.slotId,
    required this.resolutionKey,
    required this.subjectId,
    required this.subjectName,
    required this.day,
    required this.startPeriod,
    required this.duration,
    this.room = '',
    required this.activeWeeks,
    this.isReschedule = false,
    this.beforeSummary,
    this.splitOriginalSlotId,
    this.splitRemainingWeeks,
    this.conflictWarning,
    this.selected = true,
    this.validationWarning,
    this.sourceFile,
  });

  final String id;
  final String slotId;
  final String resolutionKey;
  String subjectId;
  String subjectName;
  int day;
  int startPeriod;
  int duration;
  String room;
  List<int> activeWeeks;
  final bool isReschedule;
  String? beforeSummary;

  /// 单周/部分周调课时：原排课槽位 ID 及剔除调课周后保留的周次（若为空则软删原槽位）。
  String? splitOriginalSlotId;
  List<int>? splitRemainingWeeks;
  String? conflictWarning;
  bool selected;
  String? validationWarning;
  final String? sourceFile;

  bool get isValid => validationWarning == null;
  int get endPeriod => startPeriod + duration - 1;

  Map<String, dynamic> toJson() => {
    'id': id,
    'slotId': slotId,
    'resolutionKey': resolutionKey,
    'subjectId': subjectId,
    'subjectName': subjectName,
    'day': day,
    'startPeriod': startPeriod,
    'duration': duration,
    'room': room,
    'activeWeeks': activeWeeks,
    'isReschedule': isReschedule,
    'beforeSummary': beforeSummary,
    'splitOriginalSlotId': splitOriginalSlotId,
    'splitRemainingWeeks': splitRemainingWeeks,
    'conflictWarning': conflictWarning,
    'selected': selected,
    'validationWarning': validationWarning,
    'sourceFile': sourceFile,
  };

  factory StagedScheduleSlotOp.fromJson(Map<String, dynamic> json) {
    return StagedScheduleSlotOp(
      id: (json['id'] ?? '').toString(),
      slotId: (json['slotId'] ?? '').toString(),
      resolutionKey: (json['resolutionKey'] ?? '').toString(),
      subjectId: (json['subjectId'] ?? '').toString(),
      subjectName: (json['subjectName'] ?? '').toString(),
      day: _asInt(json['day'], 1),
      startPeriod: _asInt(json['startPeriod'], 1),
      duration: _asInt(json['duration'], 2),
      room: (json['room'] ?? '').toString(),
      activeWeeks: _asIntList(json['activeWeeks']),
      isReschedule: json['isReschedule'] == true,
      beforeSummary: json['beforeSummary'] as String?,
      splitOriginalSlotId: json['splitOriginalSlotId'] as String?,
      splitRemainingWeeks: json['splitRemainingWeeks'] is List
          ? _asIntList(json['splitRemainingWeeks'])
          : null,
      conflictWarning: json['conflictWarning'] as String?,
      selected: json['selected'] != false,
      validationWarning: json['validationWarning'] as String?,
      sourceFile: json['sourceFile'] as String?,
    );
  }
}

/// 待确认的 DDL / 考试写入操作。
class StagedTaskEventOp {
  StagedTaskEventOp({
    required this.id,
    required this.event,
    this.resolutionKey,
    this.subjectName,
    this.isPossibleDuplicate = false,
    this.duplicateReason,
    this.selected = true,
    this.validationWarning,
    this.sourceFile,
  });

  final String id;
  TaskEvent event;
  final String? resolutionKey;
  String? subjectName;
  bool isPossibleDuplicate;
  String? duplicateReason;
  bool selected;
  String? validationWarning;
  final String? sourceFile;

  bool get isValid => validationWarning == null;

  Map<String, dynamic> toJson() => {
    'id': id,
    'event': event.toMap(),
    'resolutionKey': resolutionKey,
    'subjectName': subjectName,
    'isPossibleDuplicate': isPossibleDuplicate,
    'duplicateReason': duplicateReason,
    'selected': selected,
    'validationWarning': validationWarning,
    'sourceFile': sourceFile,
  };

  factory StagedTaskEventOp.fromJson(Map<String, dynamic> json) {
    final rawEvent = json['event'];
    final eventMap = rawEvent is Map
        ? Map<String, dynamic>.from(rawEvent)
        : <String, dynamic>{};
    return StagedTaskEventOp(
      id: (json['id'] ?? '').toString(),
      event: TaskEvent.fromMap(eventMap),
      resolutionKey: json['resolutionKey'] as String?,
      subjectName: json['subjectName'] as String?,
      isPossibleDuplicate: json['isPossibleDuplicate'] == true,
      duplicateReason: json['duplicateReason'] as String?,
      selected: json['selected'] != false,
      validationWarning: json['validationWarning'] as String?,
      sourceFile: json['sourceFile'] as String?,
    );
  }
}

/// 待确认的课程 Markdown 速记操作。
class StagedCourseNoteOp {
  StagedCourseNoteOp({
    required this.id,
    required this.note,
    required this.resolutionKey,
    required this.subjectName,
    this.selected = true,
    this.validationWarning,
    this.sourceFile,
  });

  final String id;
  CourseNote note;
  final String resolutionKey;
  String subjectName;
  bool selected;
  String? validationWarning;
  final String? sourceFile;

  bool get isValid => validationWarning == null;

  Map<String, dynamic> toJson() => {
    'id': id,
    'note': note.toMap(),
    'resolutionKey': resolutionKey,
    'subjectName': subjectName,
    'selected': selected,
    'validationWarning': validationWarning,
    'sourceFile': sourceFile,
  };

  factory StagedCourseNoteOp.fromJson(Map<String, dynamic> json) {
    final rawNote = json['note'];
    final noteMap = rawNote is Map
        ? Map<String, dynamic>.from(rawNote)
        : <String, dynamic>{};
    return StagedCourseNoteOp(
      id: (json['id'] ?? '').toString(),
      note: CourseNote.fromMap(noteMap),
      resolutionKey: (json['resolutionKey'] ?? '').toString(),
      subjectName: (json['subjectName'] ?? '').toString(),
      selected: json['selected'] != false,
      validationWarning: json['validationWarning'] as String?,
      sourceFile: json['sourceFile'] as String?,
    );
  }
}

/// 待确认的课程题库写入操作。
class StagedQuizQuestionOp {
  StagedQuizQuestionOp({
    required this.id,
    required this.question,
    required this.resolutionKey,
    required this.subjectName,
    this.selected = true,
    this.validationWarning,
    this.sourceFile,
  });

  final String id;
  QuizQuestion question;
  final String resolutionKey;
  String subjectName;
  bool selected;
  String? validationWarning;
  final String? sourceFile;

  bool get isValid => validationWarning == null;

  Map<String, dynamic> toJson() => {
    'id': id,
    'question': question.toMap(),
    'resolutionKey': resolutionKey,
    'subjectName': subjectName,
    'selected': selected,
    'validationWarning': validationWarning,
    'sourceFile': sourceFile,
  };

  factory StagedQuizQuestionOp.fromJson(Map<String, dynamic> json) {
    final rawQuestion = json['question'];
    final questionMap = rawQuestion is Map
        ? Map<String, dynamic>.from(rawQuestion)
        : <String, dynamic>{};
    return StagedQuizQuestionOp(
      id: (json['id'] ?? '').toString(),
      question: QuizQuestion.fromMap(questionMap),
      resolutionKey: (json['resolutionKey'] ?? '').toString(),
      subjectName: (json['subjectName'] ?? '').toString(),
      selected: json['selected'] != false,
      validationWarning: json['validationWarning'] as String?,
      sourceFile: json['sourceFile'] as String?,
    );
  }
}

/// 完整的 AI 预览操作计划（100% Preview-Before-Write 的单一事实源）。
class AiActionPlan {
  AiActionPlan({
    required this.workflowKind,
    required this.summary,
    this.reply = '',
    required this.activeSemesterId,
    required this.activeSemesterName,
    this.targetSemesterMode = AiTargetSemesterMode.activeSemester,
    this.newSemesterName = '',
    this.newSemesterStart,
    this.subjectResolutions = const [],
    this.subjects = const [],
    this.scheduleSlots = const [],
    this.taskEvents = const [],
    this.courseNotes = const [],
    this.quizQuestions = const [],
    this.warnings = const [],
    this.truncationNotes = const [],
  });

  final AiWorkflowKind workflowKind;
  final String summary;

  /// 面向用户的自然中文 Markdown 回复正文（查询类直接呈现结论，写入类作为审阅清单前的引导说明）。
  final String reply;
  final String activeSemesterId;
  final String activeSemesterName;
  AiTargetSemesterMode targetSemesterMode;
  String newSemesterName;
  DateTime? newSemesterStart;

  final List<AiSubjectResolution> subjectResolutions;
  final List<StagedSubjectOp> subjects;
  final List<StagedScheduleSlotOp> scheduleSlots;
  final List<StagedTaskEventOp> taskEvents;
  final List<StagedCourseNoteOp> courseNotes;
  final List<StagedQuizQuestionOp> quizQuestions;
  final List<String> warnings;
  final List<String> truncationNotes;

  bool get hasUnresolvedAmbiguity =>
      targetSemesterMode == AiTargetSemesterMode.activeSemester &&
      subjectResolutions.any((r) => r.needsDisambiguation);

  int get totalCount =>
      subjects.length +
      scheduleSlots.length +
      taskEvents.length +
      courseNotes.length +
      quizQuestions.length;

  int get selectedCount =>
      subjects.where((e) => e.selected && e.isValid).length +
      scheduleSlots.where((e) => e.selected && e.isValid).length +
      taskEvents.where((e) => e.selected && e.isValid).length +
      courseNotes.where((e) => e.selected && e.isValid).length +
      quizQuestions.where((e) => e.selected && e.isValid).length;

  bool get isEmpty => totalCount == 0;

  /// 用户在预览顶部的消歧条中切换某科目的归属（复用已有科目 或 改为新建科目），
  /// 自动联动更新该计划下所有关联的科目、排课、DDL、笔记、题目外键。
  void resolveSubjectTarget(
    String resolutionKey, {
    AiSubjectCandidate? existingCandidate,
    required String newUuidIfCreate,
  }) {
    final res = subjectResolutions
        .cast<AiSubjectResolution?>()
        .firstWhere((r) => r?.key == resolutionKey, orElse: () => null);
    if (res == null) return;

    final String nextSubjectId;
    final String nextName;
    if (existingCandidate != null) {
      res.createNew = false;
      res.matchedSubjectId = existingCandidate.subjectId;
      res.matchedSubjectName = existingCandidate.name;
      res.assignedSubjectId = existingCandidate.subjectId;
      res.userConfirmed = true;
      nextSubjectId = existingCandidate.subjectId;
      nextName = existingCandidate.name;
    } else {
      res.createNew = true;
      res.matchedSubjectId = null;
      res.matchedSubjectName = null;
      res.assignedSubjectId = newUuidIfCreate;
      res.userConfirmed = true;
      nextSubjectId = newUuidIfCreate;
      nextName = res.proposedName;
    }

    for (final s in subjects.where((e) => e.resolutionKey == resolutionKey)) {
      s.subjectId = nextSubjectId;
      s.isNew = res.createNew;
      if (!res.createNew) {
        s.name = nextName;
      } else {
        s.name = res.proposedName;
      }
    }
    for (final slot
        in scheduleSlots.where((e) => e.resolutionKey == resolutionKey)) {
      final targetChanged = slot.subjectId != nextSubjectId;
      slot.subjectId = nextSubjectId;
      slot.subjectName = nextName;
      if (targetChanged) {
        // 切换目标科目时清空旧科目的原槽位拆分引用，防止误拆原科目课程
        slot.splitOriginalSlotId = null;
        slot.splitRemainingWeeks = null;
        slot.beforeSummary = null;
      }
    }
    for (final task
        in taskEvents.where((e) => e.resolutionKey == resolutionKey)) {
      task.event = task.event.copyWith(subjectId: nextSubjectId);
      task.subjectName = nextName;
    }
    for (final note
        in courseNotes.where((e) => e.resolutionKey == resolutionKey)) {
      note.note = note.note.copyWith(subjectId: nextSubjectId);
      note.subjectName = nextName;
    }
    for (final quiz
        in quizQuestions.where((e) => e.resolutionKey == resolutionKey)) {
      quiz.question = quiz.question.copyWith(subjectId: nextSubjectId);
      quiz.subjectName = nextName;
    }
  }

  Map<String, dynamic> toJson() => {
    'workflowKind': workflowKind.value,
    'summary': summary,
    'reply': reply,
    'activeSemesterId': activeSemesterId,
    'activeSemesterName': activeSemesterName,
    'targetSemesterMode': targetSemesterMode.name,
    'newSemesterName': newSemesterName,
    'newSemesterStart': newSemesterStart?.toIso8601String(),
    'subjectResolutions': subjectResolutions.map((r) => r.toJson()).toList(),
    'subjects': subjects.map((s) => s.toJson()).toList(),
    'scheduleSlots': scheduleSlots.map((s) => s.toJson()).toList(),
    'taskEvents': taskEvents.map((t) => t.toJson()).toList(),
    'courseNotes': courseNotes.map((n) => n.toJson()).toList(),
    'quizQuestions': quizQuestions.map((q) => q.toJson()).toList(),
    'warnings': warnings,
    'truncationNotes': truncationNotes,
  };

  factory AiActionPlan.fromJson(Map<String, dynamic> json) {
    final modeRaw = (json['targetSemesterMode'] ?? '').toString();
    final targetMode = AiTargetSemesterMode.values.firstWhere(
      (m) => m.name == modeRaw,
      orElse: () => AiTargetSemesterMode.activeSemester,
    );
    final newSemStartRaw = json['newSemesterStart'] as String?;

    return AiActionPlan(
      workflowKind: AiWorkflowKind.fromValue(
        (json['workflowKind'] ?? '').toString(),
      ),
      summary: (json['summary'] ?? '').toString(),
      reply: (json['reply'] ?? '').toString(),
      activeSemesterId: (json['activeSemesterId'] ?? '').toString(),
      activeSemesterName: (json['activeSemesterName'] ?? '').toString(),
      targetSemesterMode: targetMode,
      newSemesterName: (json['newSemesterName'] ?? '').toString(),
      newSemesterStart: newSemStartRaw != null && newSemStartRaw.isNotEmpty
          ? DateTime.tryParse(newSemStartRaw)
          : null,
      subjectResolutions: _mapList(
        json['subjectResolutions'],
        AiSubjectResolution.fromJson,
      ),
      subjects: _mapList(json['subjects'], StagedSubjectOp.fromJson),
      scheduleSlots: _mapList(
        json['scheduleSlots'],
        StagedScheduleSlotOp.fromJson,
      ),
      taskEvents: _mapList(json['taskEvents'], StagedTaskEventOp.fromJson),
      courseNotes: _mapList(json['courseNotes'], StagedCourseNoteOp.fromJson),
      quizQuestions: _mapList(
        json['quizQuestions'],
        StagedQuizQuestionOp.fromJson,
      ),
      warnings: _asStringList(json['warnings']),
      truncationNotes: _asStringList(json['truncationNotes']),
    );
  }
}

int _asInt(dynamic value, int fallback) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim()) ?? fallback;
  return fallback;
}

double _asDouble(dynamic value, double fallback) {
  if (value is double) return value;
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value.trim()) ?? fallback;
  return fallback;
}

List<int> _asIntList(dynamic value) {
  if (value is! List) return <int>[];
  return [
    for (final item in value)
      if (item is int)
        item
      else if (item is num)
        item.toInt()
      else if (item is String && int.tryParse(item.trim()) != null)
        int.parse(item.trim()),
  ];
}

List<String> _asStringList(dynamic value) {
  if (value is! List) return <String>[];
  return [for (final item in value) item.toString()];
}

List<T> _mapList<T>(dynamic raw, T Function(Map<String, dynamic>) parser) {
  if (raw is! List) return <T>[];
  return [
    for (final item in raw)
      if (item is Map) parser(Map<String, dynamic>.from(item)),
  ];
}

/// 单次 AI 批量写入的前置快照，用于 Toast 与工作台内的“一键撤销本次 AI 导入”。
class AiUndoSnapshot {
  const AiUndoSnapshot({
    required this.summaryLabel,
    this.committedAtIso = '',
    this.createdSemesterId,
    this.createdSubjectIds = const [],
    this.createdSlotIds = const [],
    this.createdTaskIds = const [],
    this.createdNoteIds = const [],
    this.createdQuestionIds = const [],
    this.previousSubjectRows = const [],
    this.previousSlotRows = const [],
    this.previousActiveSemesterId,
  });

  final String summaryLabel;

  /// 本次 AI 原子提交写入所有记录时使用的统一 UTC `updated_at` 戳，用于版本校验防误覆后续手动编辑。
  final String committedAtIso;
  final String? createdSemesterId;
  final List<String> createdSubjectIds;
  final List<String> createdSlotIds;
  final List<String> createdTaskIds;
  final List<String> createdNoteIds;
  final List<String> createdQuestionIds;
  final List<Map<String, dynamic>> previousSubjectRows;
  final List<Map<String, dynamic>> previousSlotRows;
  final String? previousActiveSemesterId;

  bool get isEmpty =>
      createdSemesterId == null &&
      createdSubjectIds.isEmpty &&
      createdSlotIds.isEmpty &&
      createdTaskIds.isEmpty &&
      createdNoteIds.isEmpty &&
      createdQuestionIds.isEmpty &&
      previousSubjectRows.isEmpty &&
      previousSlotRows.isEmpty;
}

/// 一键撤销执行结果（区分已撤销项与因用户后续手动修改而受保护跳过的项）。
class AiUndoResult {
  const AiUndoResult({
    required this.revertedCount,
    required this.skippedModifiedCount,
    this.skippedLabels = const [],
  });

  final int revertedCount;
  final int skippedModifiedCount;
  final List<String> skippedLabels;

  bool get hasSkipped => skippedModifiedCount > 0;

  String buildSummaryMessage() {
    if (revertedCount == 0 && skippedModifiedCount > 0) {
      return '已保留 $skippedModifiedCount 项后续手动修改的记录，未覆盖';
    }
    if (skippedModifiedCount > 0) {
      return '已撤销 $revertedCount 项 AI 写入（保留 $skippedModifiedCount 项后续手动修改）';
    }
    return '已撤销本次 AI 导入';
  }
}

/// 会话级最近一次 AI 写入的持久撤销记录（避免用户错过 6 秒 Toast 后无法撤销）。
class AiUndoHistory {
  AiUndoHistory._();

  static final AiUndoHistory instance = AiUndoHistory._();
  static const int _maxTrackedCommits = 16;

  final ValueNotifier<AiUndoSnapshot?> lastSnapshot = ValueNotifier(null);

  /// 映射 `committedAtIso -> { 'table::id': serverUpdatedAt }`，
  /// 保证 4 秒自动云同步将本地 `updated_at` 改写为服务端 `server_updated_at` 后，
  /// 一键撤销依然准确识别未改记录并跳过用户手动修改（DATA-11 / VER-AI-01）。
  final Map<String, Map<String, String>> _syncedVersionsByCommit = {};

  void record(AiUndoSnapshot snapshot) {
    if (snapshot.isEmpty) return;
    lastSnapshot.value = snapshot;
    if (snapshot.committedAtIso.isNotEmpty) {
      _syncedVersionsByCommit.putIfAbsent(
        snapshot.committedAtIso,
        () => <String, String>{},
      );
      while (_syncedVersionsByCommit.length > _maxTrackedCommits) {
        _syncedVersionsByCommit.remove(_syncedVersionsByCommit.keys.first);
      }
    }
  }

  void clearIfMatches(AiUndoSnapshot snapshot) {
    final current = lastSnapshot.value;
    if (snapshot.committedAtIso.isNotEmpty) {
      _syncedVersionsByCommit.remove(snapshot.committedAtIso);
    }
    if (current == null) return;
    if (identical(current, snapshot) ||
        (current.committedAtIso.isNotEmpty &&
            current.committedAtIso == snapshot.committedAtIso &&
            current.summaryLabel == snapshot.summaryLabel)) {
      lastSnapshot.value = null;
    }
  }

  void recordSyncedRow({
    required String table,
    required String id,
    required String expectedLocalUpdatedAt,
    required String serverUpdatedAt,
  }) {
    if (expectedLocalUpdatedAt.isEmpty || serverUpdatedAt.isEmpty) return;
    final rowKey = '$table::$id';
    // 同时登记到 expectedLocalUpdatedAt 对应的 commit 桶（即使 snapshot 未经 AiUndoHistory.record 直接调用）
    final directMap = _syncedVersionsByCommit.putIfAbsent(
      expectedLocalUpdatedAt,
      () => <String, String>{},
    );
    directMap[rowKey] = serverUpdatedAt;
    for (final entry in _syncedVersionsByCommit.entries) {
      if (entry.key == expectedLocalUpdatedAt ||
          entry.value[rowKey] == expectedLocalUpdatedAt) {
        entry.value[rowKey] = serverUpdatedAt;
      }
    }
    while (_syncedVersionsByCommit.length > _maxTrackedCommits) {
      _syncedVersionsByCommit.remove(_syncedVersionsByCommit.keys.first);
    }
  }

  bool matchesRowVersion(
    AiUndoSnapshot snapshot,
    String table,
    String id,
    String? currentUpdatedAt,
  ) {
    if (snapshot.committedAtIso.isEmpty) return true;
    if (currentUpdatedAt == snapshot.committedAtIso) return true;
    final tracked =
        _syncedVersionsByCommit[snapshot.committedAtIso]?['$table::$id'];
    return tracked != null && currentUpdatedAt == tracked;
  }

  void clear() {
    lastSnapshot.value = null;
    _syncedVersionsByCommit.clear();
  }
}

/// 原子提交返回摘要。
class AiCommitResult {
  const AiCommitResult({
    required this.subjectCount,
    required this.slotCount,
    required this.taskCount,
    required this.noteCount,
    required this.quizCount,
    required this.undoSnapshot,
    required this.touchedScheduleTables,
    this.createdSemesterId,
    this.primarySubjectId,
  });

  final int subjectCount;
  final int slotCount;
  final int taskCount;
  final int noteCount;
  final int quizCount;
  final AiUndoSnapshot undoSnapshot;
  final bool touchedScheduleTables;
  final String? createdSemesterId;
  final String? primarySubjectId;

  int get totalApplied =>
      subjectCount + slotCount + taskCount + noteCount + quizCount;

  String buildSummaryMessage() {
    final parts = <String>[
      if (createdSemesterId != null) '新建课表集',
      if (subjectCount > 0) '$subjectCount 门课程',
      if (slotCount > 0) '$slotCount 条排课',
      if (taskCount > 0) '$taskCount 条 DDL/考试',
      if (noteCount > 0) '$noteCount 篇速记',
      if (quizCount > 0) '$quizCount 道题',
    ];
    if (parts.isEmpty) return '未写入新数据';
    return '已写入 ${parts.join('、')}';
  }
}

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
  final String? beforeSummary;

  /// 单周/部分周调课时：原排课槽位 ID 及剔除调课周后保留的周次（若为空则软删原槽位）。
  final String? splitOriginalSlotId;
  final List<int>? splitRemainingWeeks;
  String? conflictWarning;
  bool selected;
  String? validationWarning;
  final String? sourceFile;

  bool get isValid => validationWarning == null;
  int get endPeriod => startPeriod + duration - 1;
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
}

/// 完整的 AI 预览操作计划（100% Preview-Before-Write 的单一事实源）。
class AiActionPlan {
  AiActionPlan({
    required this.workflowKind,
    required this.summary,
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
      slot.subjectId = nextSubjectId;
      slot.subjectName = nextName;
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

  final ValueNotifier<AiUndoSnapshot?> lastSnapshot = ValueNotifier(null);

  void record(AiUndoSnapshot snapshot) {
    if (snapshot.isEmpty) return;
    lastSnapshot.value = snapshot;
  }

  void clearIfMatches(AiUndoSnapshot snapshot) {
    final current = lastSnapshot.value;
    if (current == null) return;
    if (identical(current, snapshot) ||
        (current.committedAtIso.isNotEmpty &&
            current.committedAtIso == snapshot.committedAtIso &&
            current.summaryLabel == snapshot.summaryLabel)) {
      lastSnapshot.value = null;
    }
  }

  void clear() {
    lastSnapshot.value = null;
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

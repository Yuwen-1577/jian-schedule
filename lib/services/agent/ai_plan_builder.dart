import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../../models/ai/ai_action_plan.dart';
import '../../models/ai/ai_context_snapshot.dart';
import '../../models/course.dart';
import '../../models/workspace/workspace_models.dart';
import '../../utils/constants.dart';
import '../ai_quiz_generator.dart';
import '../ai_target_resolver.dart';

/// 共享的 AI 工作台操作计划构建器与合并器：
/// 统一处理科目消歧（`AiTargetResolver`）、相对教学周换算、调课原槽位匹配、
/// 全实体冲突/越界校验以及多工具调用（`stage_workspace_plan` + `generate_quizzes`）结果合并。
class AiPlanBuilder {
  AiPlanBuilder._();

  static const _uuid = Uuid();

  /// 从解码后的 JSON Map 与可选 Step B 题目列表构建并校验 `AiActionPlan`。
  static AiActionPlan buildFromDecodedJson({
    required Map<String, dynamic> decoded,
    required AiWorkflowKind workflowKind,
    required AiContextSnapshot context,
    List<AiAttachmentLike> attachmentMetadata = const [],
    List<({String subjectName, String? sourceFile, QuizQuestion question})>
    stepBQuestions = const [],
    bool validateAgainstWorkspace = true,
    bool runValidation = true,
  }) {
    final existingSubjects =
        validateAgainstWorkspace ? context.subjects : const <Subject>[];
    final existingCourses =
        validateAgainstWorkspace ? context.courses : const <Course>[];
    final existingTasks =
        validateAgainstWorkspace ? context.pendingTasks : const <TaskEvent>[];

    final resolutionByKey = <String, AiSubjectResolution>{};
    var newColorIndex = 0;

    AiSubjectResolution ensureResolution(
      String rawName, {
      String teacher = '',
      String note = '',
    }) {
      final trimmed = rawName.trim().isEmpty ? '未命名课程' : rawName.trim();
      final key = AiTargetResolver.normalizeName(trimmed);
      final normalizedKey = key.isEmpty ? trimmed : key;
      final existing = resolutionByKey[normalizedKey];
      if (existing != null) return existing;

      final resolved = AiTargetResolver.resolveSubject(
        key: normalizedKey,
        proposedName: trimmed,
        proposedTeacher: teacher,
        proposedNote: note,
        existingSubjects: existingSubjects,
        fallbackColorValue: AiTargetResolver.pickNextColor(
          existingSubjects,
          newColorIndex++,
        ),
      );
      resolutionByKey[normalizedKey] = resolved;
      return resolved;
    }

    // 1. 解析科目（按规范化名称跨多附件去重）
    final stagedSubjects = <StagedSubjectOp>[];
    final seenSubjectKeys = <String>{};
    for (final raw in extractRawList(decoded['subjects'])) {
      if (raw is! Map) continue;
      final name = (raw['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      final teacher = (raw['teacher'] ?? '').toString().trim();
      final note = (raw['note'] ?? '').toString().trim();
      final sourceFile = optStr(raw['sourceFile']);
      final res = ensureResolution(name, teacher: teacher, note: note);
      if (!seenSubjectKeys.add(res.key)) continue;

      if (res.createNew || note.isNotEmpty || teacher.isNotEmpty) {
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.displayTargetName,
            teacher: teacher,
            colorValue: res.proposedColorValue,
            note: note,
            isNew: res.createNew,
            sourceFile: sourceFile,
          ),
        );
      }
    }

    // 2. 解析排课与调课
    final stagedSlots = <StagedScheduleSlotOp>[];
    for (final raw in extractRawList(decoded['scheduleSlots'])) {
      if (raw is! Map) continue;
      final subjName =
          (raw['subjectName'] ?? raw['name'] ?? '').toString().trim();
      if (subjName.isEmpty) continue;
      final res = ensureResolution(subjName);
      if (res.createNew && !seenSubjectKeys.contains(res.key)) {
        seenSubjectKeys.add(res.key);
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.proposedName,
            colorValue: res.proposedColorValue,
            isNew: true,
            sourceFile: optStr(raw['sourceFile']),
          ),
        );
      }

      final day = readInt(raw['day'], 1);
      final startPeriod = readInt(raw['startPeriod'], 1);
      final duration = readInt(raw['duration'], 2);
      final room = (raw['room'] ?? '').toString().trim();
      final action =
          (raw['action'] ?? 'create').toString().trim().toLowerCase();
      final moveWeeks = readWeekList(raw['moveWeeks']);
      final parsedWeeks = readWeekList(raw['activeWeeks']);
      final isReschedule = action == 'reschedule';

      // 严禁对缺失的调课周次或排课周次盲目默认 1-16 周（P1-16）
      final List<int> activeWeeks;
      String? missingWeeksWarning;
      if (isReschedule) {
        activeWeeks = moveWeeks.isNotEmpty ? moveWeeks : parsedWeeks;
        if (activeWeeks.isEmpty) {
          missingWeeksWarning = 'AI 未提取出明确调课周次，已取消默认勾选以防大范围误调';
        }
      } else {
        activeWeeks = parsedWeeks.isNotEmpty ? parsedWeeks : moveWeeks;
        if (activeWeeks.isEmpty) {
          missingWeeksWarning = '缺少明确上课周次，请核对后再勾选';
        }
      }

      String? splitOriginalSlotId;
      List<int>? splitRemainingWeeks;
      String? beforeSummary;

      if (isReschedule && activeWeeks.isNotEmpty) {
        final origDay = readNullableInt(raw['originalDay']);
        final origStart = readNullableInt(raw['originalStartPeriod']);
        final match = findSlotForReschedule(
          courses: existingCourses,
          subjectId: res.matchedSubjectId,
          subjectName: res.displayTargetName,
          origDay: origDay,
          origStartPeriod: origStart,
        );
        if (match != null) {
          splitOriginalSlotId = match.id;
          splitRemainingWeeks = match.activeWeeks
              .where((w) => !activeWeeks.contains(w))
              .toList()
            ..sort();
          beforeSummary =
              '原排课：周${weekdayShortNames[(match.day - 1).clamp(0, 6)]} '
              '第${match.startPeriod}-${match.endPeriod}节 '
              '${match.room}（${match.formattedWeeks}）';
        }
      }

      stagedSlots.add(
        StagedScheduleSlotOp(
          id: _uuid.v4(),
          slotId: _uuid.v4(),
          resolutionKey: res.key,
          subjectId: res.assignedSubjectId,
          subjectName: res.displayTargetName,
          day: day,
          startPeriod: startPeriod,
          duration: duration,
          room: room,
          activeWeeks: activeWeeks,
          isReschedule: isReschedule,
          beforeSummary: beforeSummary,
          splitOriginalSlotId: splitOriginalSlotId,
          splitRemainingWeeks: splitRemainingWeeks,
          selected: missingWeeksWarning == null,
          validationWarning: missingWeeksWarning,
          sourceFile: optStr(raw['sourceFile']),
        ),
      );
    }

    // 3. 解析 DDL / 考试（支持相对教学周精确换算公历日期）
    final stagedTasks = <StagedTaskEventOp>[];
    for (final raw in extractRawList(decoded['taskEvents'])) {
      if (raw is! Map) continue;
      final title = (raw['title'] ?? '').toString().trim();
      if (title.isEmpty) continue;
      final subjName = (raw['subjectName'] ?? '').toString().trim();
      AiSubjectResolution? res;
      if (subjName.isNotEmpty) {
        res = ensureResolution(subjName);
        if (res.createNew && !seenSubjectKeys.contains(res.key)) {
          seenSubjectKeys.add(res.key);
          stagedSubjects.add(
            StagedSubjectOp(
              id: _uuid.v4(),
              resolutionKey: res.key,
              subjectId: res.assignedSubjectId,
              semesterId: context.semesterId,
              name: res.proposedName,
              colorValue: res.proposedColorValue,
              isNew: true,
              sourceFile: optStr(raw['sourceFile']),
            ),
          );
        }
      }

      final resolvedDueAt = resolveTaskDueAt(
        rawDueAt: (raw['dueAt'] ?? '').toString().trim(),
        relativeWeek: readNullableInt(raw['relativeWeek']),
        relativeWeekday: readNullableInt(raw['relativeWeekday']),
        relativeTime: (raw['relativeTime'] ?? '23:59').toString().trim(),
        semesterStart: context.semesterStart,
      );
      final missingDueAtWarning = resolvedDueAt == null
          ? 'AI 未提取到明确截止时间，已取消默认勾选（请手动确认日期）'
          : null;
      final placeholderDue = DateTime(
        context.now.year,
        context.now.month,
        context.now.day,
        23,
        59,
      );

      final kind = TaskEventKind.fromValue((raw['kind'] ?? 'ddl').toString());
      final event = TaskEvent(
        id: _uuid.v4(),
        semesterId: context.semesterId,
        subjectId: res?.assignedSubjectId,
        kind: kind,
        title: title,
        dueAt: resolvedDueAt ?? placeholderDue,
        location: (raw['location'] ?? '').toString().trim(),
        note: (raw['note'] ?? '').toString().trim(),
        reminderMinutesBefore: kind == TaskEventKind.exam ? 120 : 60,
      );

      stagedTasks.add(
        StagedTaskEventOp(
          id: _uuid.v4(),
          event: event,
          resolutionKey: res?.key,
          subjectName: res?.displayTargetName,
          selected: missingDueAtWarning == null,
          validationWarning: missingDueAtWarning,
          sourceFile: optStr(raw['sourceFile']),
        ),
      );
    }

    // 4. 解析 Markdown 速记
    final stagedNotes = <StagedCourseNoteOp>[];
    for (final raw in extractRawList(decoded['courseNotes'])) {
      if (raw is! Map) continue;
      final title = (raw['title'] ?? '').toString().trim();
      final markdown = (raw['markdown'] ?? '').toString().trim();
      if (title.isEmpty && markdown.isEmpty) continue;
      final subjName = (raw['subjectName'] ?? '').toString().trim();
      final fallbackNoteSubject = resolutionByKey.length == 1
          ? resolutionByKey.values.first.proposedName
          : '学习速记';
      final res = ensureResolution(
        subjName.isNotEmpty ? subjName : fallbackNoteSubject,
      );
      if (res.createNew && !seenSubjectKeys.contains(res.key)) {
        seenSubjectKeys.add(res.key);
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.proposedName,
            colorValue: res.proposedColorValue,
            isNew: true,
            sourceFile: optStr(raw['sourceFile']),
          ),
        );
      }

      stagedNotes.add(
        StagedCourseNoteOp(
          id: _uuid.v4(),
          note: CourseNote(
            id: _uuid.v4(),
            subjectId: res.assignedSubjectId,
            title: title.isEmpty ? '${res.displayTargetName} · 要点速记' : title,
            markdown: markdown,
            isPinned: raw['isPinned'] == true ||
                workflowKind == AiWorkflowKind.syllabusInit,
          ),
          resolutionKey: res.key,
          subjectName: res.displayTargetName,
          sourceFile: optStr(raw['sourceFile']),
        ),
      );
    }

    // 5. 解析题库（Step A 内联题目 + Step B 章节专项生成题目）
    final stagedQuizzes = <StagedQuizQuestionOp>[];
    for (final raw in extractRawList(decoded['quizQuestions'])) {
      if (raw is! Map) continue;
      final subjName = (raw['subjectName'] ?? '').toString().trim();
      final fallbackQuizSubject = resolutionByKey.length == 1
          ? resolutionByKey.values.first.proposedName
          : '综合练习';
      final res = ensureResolution(
        subjName.isNotEmpty ? subjName : fallbackQuizSubject,
      );
      if (res.createNew && !seenSubjectKeys.contains(res.key)) {
        seenSubjectKeys.add(res.key);
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.proposedName,
            colorValue: res.proposedColorValue,
            isNew: true,
            sourceFile: optStr(raw['sourceFile']),
          ),
        );
      }
      try {
        final singleParsed = AiQuizGenerator.parseGeneratedQuestions(
          rawOutput: jsonEncode({
            'questions': [raw],
          }),
          subjectId: res.assignedSubjectId,
          fallbackChapter: '核心考点',
        );
        for (final q in singleParsed) {
          stagedQuizzes.add(
            StagedQuizQuestionOp(
              id: _uuid.v4(),
              question: q,
              resolutionKey: res.key,
              subjectName: res.displayTargetName,
              sourceFile: optStr(raw['sourceFile']),
            ),
          );
        }
      } catch (_) {}
    }

    for (final item in stepBQuestions) {
      final res = ensureResolution(item.subjectName);
      if (res.createNew && !seenSubjectKeys.contains(res.key)) {
        seenSubjectKeys.add(res.key);
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.proposedName,
            colorValue: res.proposedColorValue,
            isNew: true,
            sourceFile: item.sourceFile,
          ),
        );
      }
      stagedQuizzes.add(
        StagedQuizQuestionOp(
          id: _uuid.v4(),
          question: item.question.copyWith(subjectId: res.assignedSubjectId),
          resolutionKey: res.key,
          subjectName: res.displayTargetName,
          sourceFile: item.sourceFile,
        ),
      );
    }

    final suggestNewSemester = decoded['suggestNewSemester'] == true;
    final suggestedSemesterName =
        (decoded['suggestedSemesterName'] ?? '').toString().trim();

    final warnings = <String>[
      for (final att in attachmentMetadata)
        if (att.warningMessage != null && att.warningMessage!.isNotEmpty)
          '${att.name}：${att.warningMessage!}',
    ];
    final truncationNotes = <String>[
      for (final att in attachmentMetadata)
        if (att.wasTruncated && att.truncationNote != null)
          '${att.name}：${att.truncationNote!}',
    ];

    final plan = AiActionPlan(
      workflowKind: workflowKind,
      summary: (decoded['summary'] ?? '').toString().trim().isNotEmpty
          ? (decoded['summary'] as String).trim()
          : '已整理待确认内容，请审阅后写入工作台',
      reply: (decoded['reply'] ?? '').toString().trim(),
      activeSemesterId: context.semesterId,
      activeSemesterName: context.semesterName,
      targetSemesterMode: suggestNewSemester
          ? AiTargetSemesterMode.createNewSemester
          : AiTargetSemesterMode.activeSemester,
      newSemesterName: suggestedSemesterName.isNotEmpty
          ? suggestedSemesterName
          : '${context.semesterName}（AI 导入）',
      newSemesterStart: context.semesterStart,
      subjectResolutions: resolutionByKey.values.toList(),
      subjects: stagedSubjects,
      scheduleSlots: stagedSlots,
      taskEvents: stagedTasks,
      courseNotes: stagedNotes,
      quizQuestions: stagedQuizzes,
      warnings: warnings,
      truncationNotes: truncationNotes,
    );

    if (runValidation) {
      AiTargetResolver.validateAndAnnotatePlan(
        plan: plan,
        existingCourses: existingCourses,
        existingTasks: existingTasks,
        maxPeriod: context.maxPeriod,
      );
    }
    return plan;
  }

  /// 将新暂存的 `incoming` 计划合并到已有 `base` 计划中（同一轮内多次工具调用统一收口到单张审阅卡），
  /// 自动对齐 `subjectResolutions` 并确保新科目的 `StagedSubjectOp` 完整存在。
  static AiActionPlan mergePlans({
    AiActionPlan? base,
    required AiActionPlan incoming,
    required AiContextSnapshot context,
    bool validateAgainstWorkspace = true,
  }) {
    if (base == null) {
      return ensureQuizResolutionsAndValidate(
        plan: incoming,
        context: context,
        validateAgainstWorkspace: validateAgainstWorkspace,
      );
    }

    final existingSubjects =
        validateAgainstWorkspace ? context.subjects : const <Subject>[];
    final existingCourses =
        validateAgainstWorkspace ? context.courses : const <Course>[];
    final existingTasks =
        validateAgainstWorkspace ? context.pendingTasks : const <TaskEvent>[];

    final resolutionByKey = <String, AiSubjectResolution>{
      for (final r in base.subjectResolutions) r.key: r,
    };
    final stagedSubjects = List<StagedSubjectOp>.from(base.subjects);
    final seenSubjectKeys = <String>{
      for (final s in stagedSubjects) s.resolutionKey,
    };
    var colorOffset = resolutionByKey.length;

    AiSubjectResolution adoptResolution(AiSubjectResolution inc) {
      final existing = resolutionByKey[inc.key];
      if (existing != null) return existing;
      resolutionByKey[inc.key] = inc;
      return inc;
    }

    for (final r in incoming.subjectResolutions) {
      adoptResolution(r);
    }

    AiSubjectResolution ensureResolutionForName(String name) {
      final trimmed = name.trim().isEmpty ? '未命名课程' : name.trim();
      final norm = AiTargetResolver.normalizeName(trimmed);
      final key = norm.isEmpty ? trimmed : norm;
      final existing = resolutionByKey[key];
      if (existing != null) return existing;
      final created = AiTargetResolver.resolveSubject(
        key: key,
        proposedName: trimmed,
        existingSubjects: existingSubjects,
        fallbackColorValue: AiTargetResolver.pickNextColor(
          existingSubjects,
          colorOffset++,
        ),
      );
      resolutionByKey[key] = created;
      return created;
    }

    void ensureNewSubjectOp(AiSubjectResolution res, {String? sourceFile}) {
      if (res.createNew && seenSubjectKeys.add(res.key)) {
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.proposedName,
            teacher: res.proposedTeacher,
            colorValue: res.proposedColorValue,
            note: res.proposedNote,
            isNew: true,
            sourceFile: sourceFile,
          ),
        );
      }
    }

    for (final s in incoming.subjects) {
      final res = resolutionByKey[s.resolutionKey] ??
          ensureResolutionForName(s.name);
      if (seenSubjectKeys.add(res.key)) {
        stagedSubjects.add(
          StagedSubjectOp(
            id: s.id,
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: s.semesterId,
            name: res.displayTargetName,
            teacher: s.teacher,
            colorValue: res.proposedColorValue,
            note: s.note,
            isNew: res.createNew,
            selected: s.selected,
            validationWarning: s.validationWarning,
            sourceFile: s.sourceFile,
          ),
        );
      }
    }

    final stagedSlots = List<StagedScheduleSlotOp>.from(base.scheduleSlots);
    for (final slot in incoming.scheduleSlots) {
      final res = resolutionByKey[slot.resolutionKey] ??
          ensureResolutionForName(slot.subjectName);
      ensureNewSubjectOp(res, sourceFile: slot.sourceFile);
      stagedSlots.add(
        StagedScheduleSlotOp(
          id: slot.id,
          slotId: slot.slotId,
          resolutionKey: res.key,
          subjectId: res.assignedSubjectId,
          subjectName: res.displayTargetName,
          day: slot.day,
          startPeriod: slot.startPeriod,
          duration: slot.duration,
          room: slot.room,
          activeWeeks: slot.activeWeeks,
          isReschedule: slot.isReschedule,
          beforeSummary: slot.beforeSummary,
          splitOriginalSlotId: slot.splitOriginalSlotId,
          splitRemainingWeeks: slot.splitRemainingWeeks,
          conflictWarning: null,
          selected: slot.selected,
          validationWarning: slot.validationWarning,
          sourceFile: slot.sourceFile,
        ),
      );
    }

    final stagedTasks = List<StagedTaskEventOp>.from(base.taskEvents);
    for (final task in incoming.taskEvents) {
      AiSubjectResolution? res;
      if (task.resolutionKey != null && task.resolutionKey!.trim().isNotEmpty) {
        res = resolutionByKey[task.resolutionKey!] ??
            ensureResolutionForName(task.subjectName ?? task.resolutionKey!);
      } else if ((task.subjectName ?? '').trim().isNotEmpty) {
        res = ensureResolutionForName(task.subjectName!);
      }
      if (res != null) {
        ensureNewSubjectOp(res, sourceFile: task.sourceFile);
      }
      stagedTasks.add(
        StagedTaskEventOp(
          id: task.id,
          event: res != null
              ? task.event.copyWith(subjectId: res.assignedSubjectId)
              : task.event,
          resolutionKey: res?.key,
          subjectName: res?.displayTargetName ?? task.subjectName,
          isPossibleDuplicate: false,
          duplicateReason: null,
          selected: task.selected,
          validationWarning: task.validationWarning,
          sourceFile: task.sourceFile,
        ),
      );
    }

    final stagedNotes = List<StagedCourseNoteOp>.from(base.courseNotes);
    for (final note in incoming.courseNotes) {
      final res = resolutionByKey[note.resolutionKey] ??
          ensureResolutionForName(note.subjectName);
      ensureNewSubjectOp(res, sourceFile: note.sourceFile);
      stagedNotes.add(
        StagedCourseNoteOp(
          id: note.id,
          note: note.note.copyWith(subjectId: res.assignedSubjectId),
          resolutionKey: res.key,
          subjectName: res.displayTargetName,
          selected: note.selected,
          validationWarning: note.validationWarning,
          sourceFile: note.sourceFile,
        ),
      );
    }

    final stagedQuizzes = List<StagedQuizQuestionOp>.from(base.quizQuestions);
    for (final quiz in incoming.quizQuestions) {
      final res = resolutionByKey[quiz.resolutionKey] ??
          ensureResolutionForName(quiz.subjectName);
      ensureNewSubjectOp(res, sourceFile: quiz.sourceFile);
      stagedQuizzes.add(
        StagedQuizQuestionOp(
          id: quiz.id,
          question: quiz.question.copyWith(subjectId: res.assignedSubjectId),
          resolutionKey: res.key,
          subjectName: res.displayTargetName,
          selected: quiz.selected,
          validationWarning: quiz.validationWarning,
          sourceFile: quiz.sourceFile,
        ),
      );
    }

    final combinedWarnings = <String>{
      ...base.warnings,
      ...incoming.warnings,
    }.toList();
    final combinedTruncations = <String>{
      ...base.truncationNotes,
      ...incoming.truncationNotes,
    }.toList();

    final mergedSummary = _mergeSummaries(base.summary, incoming.summary);
    final mergedReply = base.reply.trim().isNotEmpty
        ? base.reply.trim()
        : incoming.reply.trim();
    final workflowKind = base.workflowKind != AiWorkflowKind.general
        ? base.workflowKind
        : incoming.workflowKind;
    final targetMode =
        base.targetSemesterMode == AiTargetSemesterMode.createNewSemester ||
                incoming.targetSemesterMode ==
                    AiTargetSemesterMode.createNewSemester
            ? AiTargetSemesterMode.createNewSemester
            : AiTargetSemesterMode.activeSemester;
    final newSemName = base.newSemesterName.trim().isNotEmpty
        ? base.newSemesterName
        : incoming.newSemesterName;

    final merged = AiActionPlan(
      workflowKind: workflowKind,
      summary: mergedSummary,
      reply: mergedReply,
      activeSemesterId: base.activeSemesterId,
      activeSemesterName: base.activeSemesterName,
      targetSemesterMode: targetMode,
      newSemesterName: newSemName,
      newSemesterStart: base.newSemesterStart ?? incoming.newSemesterStart,
      subjectResolutions: resolutionByKey.values.toList(),
      subjects: stagedSubjects,
      scheduleSlots: stagedSlots,
      taskEvents: stagedTasks,
      courseNotes: stagedNotes,
      quizQuestions: stagedQuizzes,
      warnings: combinedWarnings,
      truncationNotes: combinedTruncations,
    );

    // AI-06：合并前先清空既有动态冲突/重复标注，防止二次 validateAndAnnotatePlan 叠加重复告警文本
    for (final slot in merged.scheduleSlots) {
      slot.conflictWarning = null;
    }
    for (final task in merged.taskEvents) {
      task.isPossibleDuplicate = false;
      task.duplicateReason = null;
    }

    AiTargetResolver.validateAndAnnotatePlan(
      plan: merged,
      existingCourses: existingCourses,
      existingTasks: existingTasks,
      maxPeriod: context.maxPeriod,
    );
    return merged;
  }

  /// 将单科 `generate_quizzes` 产出的题目并入现有 `AiActionPlan`，自动补全缺失的
  /// `AiSubjectResolution` 与新建科目 `StagedSubjectOp`。
  static AiActionPlan mergeQuizQuestionsIntoPlan({
    AiActionPlan? base,
    required String subjectName,
    required List<QuizQuestion> questions,
    required AiContextSnapshot context,
    String? sourceFile,
    bool validateAgainstWorkspace = true,
  }) {
    final existingSubjects =
        validateAgainstWorkspace ? context.subjects : const <Subject>[];
    final trimmedSubj =
        subjectName.trim().isEmpty ? '综合练习' : subjectName.trim();
    final norm = AiTargetResolver.normalizeName(trimmedSubj);
    final key = norm.isEmpty ? trimmedSubj : norm;

    AiSubjectResolution? existingRes;
    if (base != null) {
      for (final r in base.subjectResolutions) {
        if (r.key == key ||
            AiTargetResolver.computeSubjectSimilarity(
                  trimmedSubj,
                  r.displayTargetName,
                ) >=
                0.85) {
          existingRes = r;
          break;
        }
      }
    }

    final res =
        existingRes ??
        AiTargetResolver.resolveSubject(
          key: key,
          proposedName: trimmedSubj,
          existingSubjects: existingSubjects,
          fallbackColorValue: AiTargetResolver.pickNextColor(
            existingSubjects,
            base?.subjectResolutions.length ?? 0,
          ),
        );

    final stagedQuizzes = <StagedQuizQuestionOp>[
      for (final q in questions)
        StagedQuizQuestionOp(
          id: _uuid.v4(),
          question: q.copyWith(subjectId: res.assignedSubjectId),
          resolutionKey: res.key,
          subjectName: res.displayTargetName,
          sourceFile: sourceFile,
        ),
    ];

    final incoming = AiActionPlan(
      workflowKind: base?.workflowKind ?? AiWorkflowKind.notesToQuiz,
      summary: '为「${res.displayTargetName}」生成 ${questions.length} 道练习题',
      activeSemesterId: context.semesterId,
      activeSemesterName: context.semesterName,
      subjectResolutions: [res],
      subjects: [
        if (res.createNew)
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.proposedName,
            colorValue: res.proposedColorValue,
            isNew: true,
            sourceFile: sourceFile,
          ),
      ],
      quizQuestions: stagedQuizzes,
    );

    return mergePlans(
      base: base,
      incoming: incoming,
      context: context,
      validateAgainstWorkspace: validateAgainstWorkspace,
    );
  }

  /// 校验并确保单个 `AiActionPlan` 内所有 `StagedQuizQuestionOp` 均具备对应的 `AiSubjectResolution`
  /// （及新建时的 `StagedSubjectOp`），同时运行全实体冲突校验。
  static AiActionPlan ensureQuizResolutionsAndValidate({
    required AiActionPlan plan,
    required AiContextSnapshot context,
    bool validateAgainstWorkspace = true,
  }) {
    final existingSubjects =
        validateAgainstWorkspace ? context.subjects : const <Subject>[];
    final existingCourses =
        validateAgainstWorkspace ? context.courses : const <Course>[];
    final existingTasks =
        validateAgainstWorkspace ? context.pendingTasks : const <TaskEvent>[];

    final resolutionByKey = <String, AiSubjectResolution>{
      for (final r in plan.subjectResolutions) r.key: r,
    };
    final stagedSubjects = List<StagedSubjectOp>.from(plan.subjects);
    final seenSubjectKeys = <String>{
      for (final s in stagedSubjects) s.resolutionKey,
    };
    var colorOffset = resolutionByKey.length;
    var mutated = false;

    for (final q in plan.quizQuestions) {
      var res = resolutionByKey[q.resolutionKey];
      if (res == null) {
        final rawName =
            q.subjectName.trim().isEmpty ? '综合练习' : q.subjectName.trim();
        final norm = AiTargetResolver.normalizeName(rawName);
        final key = q.resolutionKey.trim().isNotEmpty
            ? q.resolutionKey.trim()
            : (norm.isEmpty ? rawName : norm);
        res = AiTargetResolver.resolveSubject(
          key: key,
          proposedName: rawName,
          existingSubjects: existingSubjects,
          fallbackColorValue: AiTargetResolver.pickNextColor(
            existingSubjects,
            colorOffset++,
          ),
        );
        resolutionByKey[res.key] = res;
        mutated = true;
      }
      if (q.question.subjectId != res.assignedSubjectId) {
        q.question = q.question.copyWith(subjectId: res.assignedSubjectId);
      }
      if (res.createNew && seenSubjectKeys.add(res.key)) {
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.proposedName,
            colorValue: res.proposedColorValue,
            isNew: true,
            sourceFile: q.sourceFile,
          ),
        );
        mutated = true;
      }
    }

    final resultPlan = mutated
        ? AiActionPlan(
            workflowKind: plan.workflowKind,
            summary: plan.summary,
            reply: plan.reply,
            activeSemesterId: plan.activeSemesterId,
            activeSemesterName: plan.activeSemesterName,
            targetSemesterMode: plan.targetSemesterMode,
            newSemesterName: plan.newSemesterName,
            newSemesterStart: plan.newSemesterStart,
            subjectResolutions: resolutionByKey.values.toList(),
            subjects: stagedSubjects,
            scheduleSlots: plan.scheduleSlots,
            taskEvents: plan.taskEvents,
            courseNotes: plan.courseNotes,
            quizQuestions: plan.quizQuestions,
            warnings: plan.warnings,
            truncationNotes: plan.truncationNotes,
          )
        : plan;

    // 清理既有动态冲突/重复标注，确保重复调用时不会叠加重复告警文本
    for (final slot in resultPlan.scheduleSlots) {
      slot.conflictWarning = null;
    }
    for (final task in resultPlan.taskEvents) {
      task.isPossibleDuplicate = false;
      task.duplicateReason = null;
    }

    AiTargetResolver.validateAndAnnotatePlan(
      plan: resultPlan,
      existingCourses: existingCourses,
      existingTasks: existingTasks,
      maxPeriod: context.maxPeriod,
    );
    return resultPlan;
  }

  static String _mergeSummaries(String a, String b) {
    final s1 = a.trim();
    final s2 = b.trim();
    if (s1.isEmpty) return s2;
    if (s2.isEmpty || s1 == s2) return s1;
    if (s1.contains(s2)) return s1;
    if (s2.contains(s1)) return s2;
    return '$s1；$s2';
  }

  /// 将 `AiActionPlan` 渲染为自然友好的中文 Markdown 回复正文。
  static String composePlanAssistantMarkdown(AiActionPlan plan) {
    final explicitReply = plan.reply.trim();
    final summary = plan.summary.trim();

    if (plan.isEmpty) {
      if (explicitReply.isNotEmpty) return explicitReply;
      if (summary.isNotEmpty) return summary;
      return '已收到你的消息，当前无需改动本地工作台数据。';
    }

    final parts = <String>[
      if (plan.subjects.isNotEmpty) '**${plan.subjects.length} 门课程**',
      if (plan.scheduleSlots.isNotEmpty)
        plan.scheduleSlots.any((s) => s.isReschedule)
            ? '**${plan.scheduleSlots.length} 条调课/排课**'
            : '**${plan.scheduleSlots.length} 节排课**',
      if (plan.taskEvents.isNotEmpty) '**${plan.taskEvents.length} 条待办/DDL**',
      if (plan.courseNotes.isNotEmpty) '**${plan.courseNotes.length} 篇速记**',
      if (plan.quizQuestions.isNotEmpty)
        '**${plan.quizQuestions.length} 道题目**',
    ];
    final itemsText = parts.join('、');

    final subjectNames = <String>{
      for (final s in plan.subjects)
        if (s.name.trim().isNotEmpty) s.name.trim(),
      for (final s in plan.scheduleSlots)
        if (s.subjectName.trim().isNotEmpty) s.subjectName.trim(),
      for (final t in plan.taskEvents)
        if ((t.subjectName ?? '').trim().isNotEmpty) t.subjectName!.trim(),
      for (final n in plan.courseNotes)
        if (n.subjectName.trim().isNotEmpty) n.subjectName.trim(),
      for (final q in plan.quizQuestions)
        if (q.subjectName.trim().isNotEmpty) q.subjectName.trim(),
    }.take(3).toList();
    final scopeHint =
        subjectNames.isNotEmpty ? '围绕「${subjectNames.join('、')}」' : '';

    if (explicitReply.isNotEmpty) {
      final hasReviewCue =
          explicitReply.contains('审阅') ||
          explicitReply.contains('确认') ||
          explicitReply.contains('写入') ||
          explicitReply.contains('下方');
      if (hasReviewCue) return explicitReply;
      return '$explicitReply\n\n以下是为你整理的 $itemsText，请审阅：';
    }

    final isBoilerplateSummary =
        summary.isEmpty ||
        summary == '已解析出待确认操作，请检查归属与勾选状态后应用' ||
        summary == '已整理待确认内容，请审阅后写入工作台';
    if (isBoilerplateSummary) {
      return '以下是$scopeHint为你创建的 $itemsText，请审阅：';
    }
    return '$summary\n\n以下是为你整理的 $itemsText，请审阅：';
  }

  /// 为调课操作匹配原排课槽位（用于局部周次拆分与变更前对比）。
  /// AI-02：已知 `subjectId` 时严禁回退模糊匹配误拆他课；未指明原节次且存在多条排课时绝不盲选 `.first`。
  static Course? findSlotForReschedule({
    required List<Course> courses,
    required String? subjectId,
    required String subjectName,
    int? origDay,
    int? origStartPeriod,
  }) {
    final hasSubjectId = subjectId != null && subjectId.isNotEmpty;
    final matchingSubject = courses.where((c) {
      if (hasSubjectId) return c.subjectId == subjectId;
      return AiTargetResolver.computeSubjectSimilarity(c.name, subjectName) >=
          0.82;
    }).toList();
    if (matchingSubject.isEmpty) return null;

    if (origDay != null && origStartPeriod != null) {
      final exactSlot = matchingSubject.cast<Course?>().firstWhere(
        (c) => c!.day == origDay && c.startPeriod == origStartPeriod,
        orElse: () => null,
      );
      if (exactSlot != null) return exactSlot;
    }

    if (origDay != null) {
      final sameDaySlots =
          matchingSubject.where((c) => c.day == origDay).toList();
      if (sameDaySlots.length == 1) return sameDaySlots.first;
      if (origStartPeriod != null) {
        final byPeriod = sameDaySlots.cast<Course?>().firstWhere(
          (c) => c!.startPeriod == origStartPeriod,
          orElse: () => null,
        );
        if (byPeriod != null) return byPeriod;
      }
      return null;
    }

    // 仅当该课程整学期只有唯一一条排课槽位时才允许免指定原星期/节次自动匹配
    return matchingSubject.length == 1 ? matchingSubject.first : null;
  }

  /// 解析精确公历时间或相对教学周；缺失或格式非法时返回 `null`（绝不编造“+2天 23:59”，P1-16）。
  static DateTime? resolveTaskDueAt({
    required String rawDueAt,
    required int? relativeWeek,
    required int? relativeWeekday,
    required String relativeTime,
    required DateTime semesterStart,
  }) {
    if (rawDueAt.isNotEmpty) {
      final normalized = rawDueAt.replaceAll('/', '-').replaceAll(' ', 'T');
      final parsed = DateTime.tryParse(normalized);
      if (parsed != null && parsed.year >= 2000 && parsed.year <= 2100) {
        return parsed;
      }
    }

    if (relativeWeek != null &&
        relativeWeek >= 1 &&
        relativeWeek <= maxAllowedSemesterWeeks) {
      final weekday = (relativeWeekday ?? 5).clamp(1, 7);
      final monday = normalizeSemesterStart(semesterStart);
      // IO-03：纯日历加天，免疫夏令时 23/25 小时日偏移
      final date = addCalendarDays(
        monday,
        (relativeWeek - 1) * 7 + (weekday - 1),
      );
      final (hour, minute) = parseHourMinute(relativeTime);
      return DateTime(date.year, date.month, date.day, hour, minute);
    }

    return null;
  }

  static (int, int) parseHourMinute(String raw) {
    final parts = raw.split(':');
    if (parts.length >= 2) {
      final h = int.tryParse(parts[0].trim());
      final m = int.tryParse(parts[1].trim());
      if (h != null && m != null && h >= 0 && h <= 23 && m >= 0 && m <= 59) {
        return (h, m);
      }
    }
    return (23, 59);
  }

  static List<dynamic> extractRawList(dynamic raw) {
    return raw is List ? raw : const [];
  }

  static String? optStr(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    return s.isEmpty ? null : s;
  }

  static int readInt(dynamic raw, int fallback) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse(raw?.toString() ?? '') ?? fallback;
  }

  static int? readNullableInt(dynamic raw) {
    if (raw == null) return null;
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse(raw.toString());
  }

  static List<int> readWeekList(dynamic raw) {
    if (raw is! List) return const [];
    final out = <int>[];
    for (final item in raw) {
      final w = readNullableInt(item);
      if (w != null && w >= 1 && w <= maxWeekCount) {
        out.add(w);
      }
    }
    return out.toSet().toList()..sort();
  }
}

/// 轻量化附件警告/截断元信息接口（避免 `AiPlanBuilder` 耦合具体提取实现细节）。
class AiAttachmentLike {
  const AiAttachmentLike({
    required this.name,
    this.warningMessage,
    this.wasTruncated = false,
    this.truncationNote,
  });

  final String name;
  final String? warningMessage;
  final bool wasTruncated;
  final String? truncationNote;
}

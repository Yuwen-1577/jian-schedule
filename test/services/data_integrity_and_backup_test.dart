import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/schedule_data_validator.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<(Database, DatabaseService)> _openIsolatedMemoryDb() async {
  final db = await databaseFactory.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: WorkspaceDatabaseSchema.version,
      onConfigure: DatabaseService.onConfigure,
      onCreate: DatabaseService.onCreate,
      onUpgrade: DatabaseService.onUpgrade,
      singleInstance: false,
    ),
  );
  return (db, DatabaseService.withDatabase(db));
}

Future<({String semesterId, String subjectId, String slotId, String taskId, String noteId, String questionId})>
_seedFullSubjectTree(DatabaseService service, {String? semesterId}) async {
  final semId = semesterId ?? (await service.getSemesters()).first.id;
  const subjectId = 'subj-algo';
  const slotId = 'slot-algo-1';
  const taskId = 'task-algo-1';
  const noteId = 'note-algo-1';
  const questionId = 'quiz-algo-1';

  await service.upsertSubject(
    Subject(
      id: subjectId,
      semesterId: semId,
      name: '算法设计与分析',
      teacher: '陈教授',
      colorValue: 0xFF3F51B5,
      note: '原始课程备注',
    ),
  );
  await service.upsertScheduleSlot(
    ScheduleSlot(
      id: slotId,
      subjectId: subjectId,
      day: 2,
      startPeriod: 3,
      duration: 2,
      room: '理教 204',
      activeWeeks: const [1, 2, 3, 4, 5, 6],
    ),
  );
  await service.upsertTaskEvent(
    TaskEvent(
      id: taskId,
      semesterId: semId,
      subjectId: subjectId,
      kind: TaskEventKind.exam,
      title: '期中闭卷考试',
      dueAt: DateTime(2026, 11, 12, 14, 0),
      location: '理教 101',
    ),
  );
  await service.upsertCourseNote(
    CourseNote(
      id: noteId,
      subjectId: subjectId,
      title: '动态规划专题速记',
      markdown: '# 状态转移方程\n- 背包问题',
      isPinned: true,
    ),
  );
  await service.insertQuizQuestions([
    QuizQuestion(
      id: questionId,
      subjectId: subjectId,
      chapter: '动态规划',
      kind: QuizQuestionKind.single,
      stem: '0-1 背包问题的经典时间复杂度为？',
      options: const {'A': 'O(n)', 'B': 'O(nW)', 'C': 'O(n log n)', 'D': 'O(W)'},
      answer: 'B',
      explanation: '状态数 n*W，每状态 O(1) 转移。',
    ),
  ]);
  await service.recordQuizAttempt(questionId: questionId, correct: false);

  return (
    semesterId: semId,
    subjectId: subjectId,
    slotId: slotId,
    taskId: taskId,
    noteId: noteId,
    questionId: questionId,
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('P0-01: Safe in-place upserts preserve FK child records', () {
    test('upsertSemester and upsertSubject never trigger ON DELETE CASCADE / SET NULL', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      final seeded = await _seedFullSubjectTree(service);

      // 1. 更新父表 Semester（名称与开学日期）
      final sem = (await service.getSemester(seeded.semesterId))!;
      await service.upsertSemester(
        sem.copyWith(
          name: '2026 秋季学期（已重命名）',
          semesterStart: DateTime(2026, 9, 7),
        ),
      );

      // 2. 更新父表 Subject（教师、备注、颜色）
      final subj = (await service.getSubject(seeded.subjectId))!;
      await service.upsertSubject(
        subj.copyWith(
          teacher: '陈教授（更新）',
          note: '更新后课程备注',
          colorValue: 0xFF009688,
        ),
      );

      // 3. 验证全部子表均毫发无损，且 task_events.subject_id 未被置空
      expect((await service.getSemester(seeded.semesterId))?.name, '2026 秋季学期（已重命名）');
      expect((await service.getTimeSlots(semesterId: seeded.semesterId)).length, 12);
      expect((await service.getScheduleSlotsBySubject(seeded.subjectId)).length, 1);
      expect((await service.getNotesBySubject(seeded.subjectId)).length, 1);
      expect((await service.getQuizQuestionsBySubject(seeded.subjectId)).length, 1);
      expect(
        (await service.getQuizQuestionsBySubject(seeded.subjectId, wrongOnly: true)).length,
        1,
      );
      final tasks = await service.getTaskEvents(semesterId: seeded.semesterId);
      expect(tasks.length, 1);
      expect(tasks.single.subjectId, seeded.subjectId);
    });

    test('applyRemoteChanges updates parents in-place and strips unknown columns safely', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      final seeded = await _seedFullSubjectTree(service);
      final futureIso = DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 5))
          .toIso8601String();
      final subj = (await service.getSubject(seeded.subjectId))!;

      final applied = await service.applyRemoteChanges({
        'subjects': [
          {
            ...subj.toMap(),
            'teacher': '云端同步教师',
            'updated_at': futureIso,
            'unknown_future_server_col': 'should_be_ignored',
          },
        ],
      });

      expect(applied, 1);
      expect((await service.getSubject(seeded.subjectId))?.teacher, '云端同步教师');
      expect((await service.getScheduleSlotsBySubject(seeded.subjectId)).length, 1);
      expect((await service.getNotesBySubject(seeded.subjectId)).length, 1);
      expect((await service.getQuizQuestionsBySubject(seeded.subjectId)).length, 1);
      final tasks = await service.getTaskEvents(semesterId: seeded.semesterId);
      expect(tasks.single.subjectId, seeded.subjectId);
    });

    test('AI subject update + rollback preserves all pre-existing child records', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      final seeded = await _seedFullSubjectTree(service);
      final commitClock = DateTime.utc(2026, 10, 1, 10, 0, 0);

      final plan = AiActionPlan(
        workflowKind: AiWorkflowKind.syllabusInit,
        summary: '补充算法课大纲备注',
        activeSemesterId: seeded.semesterId,
        activeSemesterName: '我的课表',
        subjectResolutions: [
          AiSubjectResolution(
            key: 'algo',
            proposedName: '算法设计与分析',
            proposedColorValue: 0xFF3F51B5,
            assignedSubjectId: seeded.subjectId,
            matchedSubjectId: seeded.subjectId,
            matchedSubjectName: '算法设计与分析',
            createNew: false,
            userConfirmed: true,
          ),
        ],
        subjects: [
          StagedSubjectOp(
            id: 'op-subj-1',
            resolutionKey: 'algo',
            subjectId: seeded.subjectId,
            semesterId: seeded.semesterId,
            name: '算法设计与分析',
            note: '平时成绩占比 40%',
            colorValue: 0xFF3F51B5,
            isNew: false,
          ),
        ],
      );

      final commit = await service.applyAiActionPlan(plan, clock: commitClock);
      expect((await service.getSubject(seeded.subjectId))?.note, contains('平时成绩占比 40%'));
      // 提交后子表完好
      expect((await service.getScheduleSlotsBySubject(seeded.subjectId)).length, 1);
      expect((await service.getNotesBySubject(seeded.subjectId)).length, 1);
      expect((await service.getQuizQuestionsBySubject(seeded.subjectId)).length, 1);
      expect(
        (await service.getTaskEvents(semesterId: seeded.semesterId)).single.subjectId,
        seeded.subjectId,
      );

      // 撤销后备注还原，且全部既有子表依然完好
      final undoRes = await service.rollbackAiUndoSnapshot(
        commit.undoSnapshot,
        clock: commitClock.add(const Duration(seconds: 5)),
      );
      expect(undoRes.revertedCount, 1);
      expect(undoRes.skippedModifiedCount, 0);
      expect((await service.getSubject(seeded.subjectId))?.note, '原始课程备注');
      expect((await service.getScheduleSlotsBySubject(seeded.subjectId)).length, 1);
      expect((await service.getNotesBySubject(seeded.subjectId)).length, 1);
      expect((await service.getQuizQuestionsBySubject(seeded.subjectId)).length, 1);
      expect(
        (await service.getQuizQuestionsBySubject(seeded.subjectId, wrongOnly: true)).length,
        1,
      );
      expect(
        (await service.getTaskEvents(semesterId: seeded.semesterId)).single.subjectId,
        seeded.subjectId,
      );
    });
  });

  group('P1-17: Version-aware AI undo & multi-split reschedule integrity', () {
    test('rollback skips post-commit user edits and cleans up quiz_attempts for rolled-back questions', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      final seeded = await _seedFullSubjectTree(service);
      final commitClock = DateTime.utc(2026, 10, 1, 12, 0, 0);

      final aiNote = CourseNote(
        id: 'ai-note-1',
        subjectId: seeded.subjectId,
        title: 'AI 生成速记',
        markdown: '初始 AI 内容',
      );
      final aiTask = TaskEvent(
        id: 'ai-task-1',
        semesterId: seeded.semesterId,
        subjectId: seeded.subjectId,
        kind: TaskEventKind.ddl,
        title: 'AI 提取作业 DDL',
        dueAt: DateTime(2026, 10, 20, 23, 59),
      );
      final aiQuiz = QuizQuestion(
        id: 'ai-quiz-1',
        subjectId: seeded.subjectId,
        chapter: '贪心',
        stem: '贪心算法需要满足最优子结构性质吗？',
        options: const {'T': '正确', 'F': '错误'},
        answer: 'T',
      );

      final plan = AiActionPlan(
        workflowKind: AiWorkflowKind.syllabusInit,
        summary: '导入大纲笔记与练习题',
        activeSemesterId: seeded.semesterId,
        activeSemesterName: '我的课表',
        subjectResolutions: [
          AiSubjectResolution(
            key: 'algo',
            proposedName: '算法设计与分析',
            proposedColorValue: 0xFF3F51B5,
            assignedSubjectId: seeded.subjectId,
            matchedSubjectId: seeded.subjectId,
            matchedSubjectName: '算法设计与分析',
            createNew: false,
            userConfirmed: true,
          ),
        ],
        subjects: [
          StagedSubjectOp(
            id: 'op-subj',
            resolutionKey: 'algo',
            subjectId: seeded.subjectId,
            semesterId: seeded.semesterId,
            name: '算法设计与分析',
            note: 'AI 追加备注',
            colorValue: 0xFF3F51B5,
            isNew: false,
          ),
        ],
        courseNotes: [
          StagedCourseNoteOp(
            id: 'op-note',
            note: aiNote,
            resolutionKey: 'algo',
            subjectName: '算法设计与分析',
          ),
        ],
        taskEvents: [
          StagedTaskEventOp(
            id: 'op-task',
            event: aiTask,
            resolutionKey: 'algo',
            subjectName: '算法设计与分析',
          ),
        ],
        quizQuestions: [
          StagedQuizQuestionOp(
            id: 'op-quiz',
            question: aiQuiz,
            resolutionKey: 'algo',
            subjectName: '算法设计与分析',
          ),
        ],
      );

      final commit = await service.applyAiActionPlan(plan, clock: commitClock);

      // 用户事后手动编辑了该科目与 AI 生成的笔记（updated_at 晚于 committedAtIso）
      final editedSubj = (await service.getSubject(seeded.subjectId))!;
      await service.upsertSubject(
        editedSubj.copyWith(
          note: '用户手动精修后的课程备注',
          sync: editedSubj.sync.markDirty(
            clock: commitClock.add(const Duration(minutes: 2)),
          ),
        ),
      );
      final notesBeforeUndo = await service.getNotesBySubject(seeded.subjectId);
      final fetchedAiNote = notesBeforeUndo.firstWhere((n) => n.id == aiNote.id);
      await service.upsertCourseNote(
        fetchedAiNote.copyWith(
          markdown: '用户手动补充后的笔记正文',
          sync: fetchedAiNote.sync.markDirty(
            clock: commitClock.add(const Duration(minutes: 3)),
          ),
        ),
      );
      // 用户还对 AI 新建题目做了一次错题作答
      await service.recordQuizAttempt(
        questionId: aiQuiz.id,
        correct: false,
        clock: commitClock.add(const Duration(minutes: 4)),
      );

      final undoRes = await service.rollbackAiUndoSnapshot(
        commit.undoSnapshot,
        clock: commitClock.add(const Duration(minutes: 5)),
      );

      // 2 项事后手动修改被保留（Subject + CourseNote），2 项未修改的被撤销（Task + QuizQuestion）
      expect(undoRes.skippedModifiedCount, 2);
      expect(undoRes.revertedCount, 2);

      // 手动修改的科目与笔记毫发无损
      expect((await service.getSubject(seeded.subjectId))?.note, '用户手动精修后的课程备注');
      final notesAfterUndo = await service.getNotesBySubject(seeded.subjectId);
      expect(
        notesAfterUndo.firstWhere((n) => n.id == aiNote.id).markdown,
        '用户手动补充后的笔记正文',
      );

      // 未改动的 AI 任务与题目被撤销，且 AI 题目关联的 quiz_attempts 同步软删
      final tasksAfterUndo = await service.getTaskEvents(semesterId: seeded.semesterId);
      expect(tasksAfterUndo.any((t) => t.id == aiTask.id), isFalse);
      final questionsAfterUndo = await service.getQuizQuestionsBySubject(seeded.subjectId);
      expect(questionsAfterUndo.any((q) => q.id == aiQuiz.id), isFalse);
      final activeAttemptsForAiQuiz = await db.query(
        'quiz_attempts',
        where: 'question_id = ? AND deleted_at IS NULL',
        whereArgs: [aiQuiz.id],
      );
      expect(activeAttemptsForAiQuiz, isEmpty);
    });

    test('multi-split reschedule on same original slot intersects remaining weeks and restores cleanly on undo', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      final seeded = await _seedFullSubjectTree(service);
      final commitClock = DateTime.utc(2026, 10, 2, 8, 0, 0);

      // 原排课周次为 [1, 2, 3, 4, 5, 6]；单次 AI 计划同时调动第 2 周和第 5 周
      final plan = AiActionPlan(
        workflowKind: AiWorkflowKind.noticeScheduleDdl,
        summary: '第 2 周与第 5 周调课',
        activeSemesterId: seeded.semesterId,
        activeSemesterName: '我的课表',
        subjectResolutions: [
          AiSubjectResolution(
            key: 'algo',
            proposedName: '算法设计与分析',
            proposedColorValue: 0xFF3F51B5,
            assignedSubjectId: seeded.subjectId,
            matchedSubjectId: seeded.subjectId,
            matchedSubjectName: '算法设计与分析',
            createNew: false,
            userConfirmed: true,
          ),
        ],
        scheduleSlots: [
          StagedScheduleSlotOp(
            id: 'op-move-w2',
            slotId: 'new-slot-w2',
            resolutionKey: 'algo',
            subjectId: seeded.subjectId,
            subjectName: '算法设计与分析',
            day: 4,
            startPeriod: 5,
            duration: 2,
            room: '理教 305',
            activeWeeks: const [2],
            isReschedule: true,
            splitOriginalSlotId: seeded.slotId,
            splitRemainingWeeks: const [1, 3, 4, 5, 6],
          ),
          StagedScheduleSlotOp(
            id: 'op-move-w5',
            slotId: 'new-slot-w5',
            resolutionKey: 'algo',
            subjectId: seeded.subjectId,
            subjectName: '算法设计与分析',
            day: 5,
            startPeriod: 1,
            duration: 2,
            room: '理教 306',
            activeWeeks: const [5],
            isReschedule: true,
            splitOriginalSlotId: seeded.slotId,
            splitRemainingWeeks: const [1, 2, 3, 4, 6],
          ),
        ],
      );

      final commit = await service.applyAiActionPlan(plan, clock: commitClock);
      final slotsAfterCommit = await service.getScheduleSlotsBySubject(seeded.subjectId);
      expect(slotsAfterCommit.length, 3);
      final origAfterCommit = slotsAfterCommit.firstWhere((s) => s.id == seeded.slotId);
      expect(origAfterCommit.activeWeeks, const [1, 3, 4, 6]);
      expect(commit.undoSnapshot.previousSlotRows.length, 1);

      final undoRes = await service.rollbackAiUndoSnapshot(
        commit.undoSnapshot,
        clock: commitClock.add(const Duration(seconds: 10)),
      );
      expect(undoRes.skippedModifiedCount, 0);
      final slotsAfterUndo = await service.getScheduleSlotsBySubject(seeded.subjectId);
      expect(slotsAfterUndo.length, 1);
      expect(slotsAfterUndo.single.id, seeded.slotId);
      expect(slotsAfterUndo.single.activeWeeks, const [1, 2, 3, 4, 5, 6]);
    });
  });

  group('P0-02: Full V3 8-table backup, validation, auto restore point & legacy compat', () {
    test('v3.0 export/import round-trips all 8 tables including unscheduled subjects and saves auto restore point', () async {
      final (srcDb, srcService) = await _openIsolatedMemoryDb();
      addTearDown(srcDb.close);

      final sem1Id = (await srcService.getSemesters()).single.id;
      const sem2Id = 'sem-2027-spring';
      await srcService.upsertSemester(
        Semester(
          id: sem2Id,
          name: '2027 春季学期',
          semesterStart: DateTime(2027, 3, 1),
          maxWeeks: 18,
          sortOrder: 1,
        ),
      );
      await srcService.saveTimeSlots(
        [
          TimeSlot(period: 1, startTime: '08:30', endTime: '09:15'),
          TimeSlot(period: 2, startTime: '09:25', endTime: '10:10'),
          TimeSlot(period: 3, startTime: '10:30', endTime: '11:15'),
          TimeSlot(period: 4, startTime: '11:25', endTime: '12:10'),
        ],
        semesterId: sem2Id,
      );

      // 学期 1：有排课的完整课程树
      await _seedFullSubjectTree(srcService, semesterId: sem1Id);

      // 学期 2：无排课的纯学习科目（挂笔记、题库、作答记录、DDL）+ 一条不挂科目的通用考试
      const unscheduledSubjId = 'subj-self-study';
      await srcService.upsertSubject(
        Subject(
          id: unscheduledSubjId,
          semesterId: sem2Id,
          name: '考研政治自学',
          teacher: '自学',
          colorValue: 0xFFE91E63,
          note: '无课表排课但保留笔记与刷题',
        ),
      );
      await srcService.upsertCourseNote(
        CourseNote(
          id: 'note-self-1',
          subjectId: unscheduledSubjId,
          title: '马原核心概念',
          markdown: '## 唯物辩证法\n- 对立统一规律',
          isPinned: true,
        ),
      );
      await srcService.insertQuizQuestions([
        QuizQuestion(
          id: 'quiz-self-1',
          subjectId: unscheduledSubjId,
          chapter: '导论',
          kind: QuizQuestionKind.flashcard,
          stem: '简述实践与认识的辩证关系',
          answer: '实践决定认识，认识反作用于实践。',
          explanation: '高频简答题',
        ),
      ]);
      await srcService.recordQuizAttempt(questionId: 'quiz-self-1', correct: true);
      await srcService.upsertTaskEvent(
        TaskEvent(
          id: 'task-general-1',
          semesterId: sem2Id,
          subjectId: null,
          kind: TaskEventKind.exam,
          title: '大学英语六级考试',
          dueAt: DateTime(2027, 6, 12, 15, 0),
          location: '综合楼 301',
        ),
      );

      final exportedJson = await srcService.exportToJson(activeSemesterId: sem2Id);
      final envelope = ScheduleDataValidator.parseAnyBackupJson(exportedJson);
      expect(envelope.isV3, isTrue);
      expect(envelope.v3!.activeSemesterId, sem2Id);
      expect(envelope.v3!.semesters.length, 2);
      expect(envelope.v3!.subjects.length, 2);
      expect(envelope.v3!.scheduleSlots.length, 1);
      expect(envelope.v3!.taskEvents.length, 2);
      expect(envelope.v3!.courseNotes.length, 2);
      expect(envelope.v3!.quizQuestions.length, 2);
      expect(envelope.v3!.quizAttempts.length, 2);

      // 导入到全新目标数据库，并验证导入前自动生成本地安全恢复点
      final (dstDb, dstService) = await _openIsolatedMemoryDb();
      addTearDown(dstDb.close);
      final tempDir = await Directory.systemTemp.createTemp('simple_schedule_rp_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final importRes = await dstService.importFromJson(
        exportedJson,
        restorePointDirResolver: () async => tempDir.path,
      );

      expect(importRes['isV3'], isTrue);
      expect(importRes['version'], '3.0');
      expect(importRes['semestersCount'], 2);
      expect(importRes['subjectsCount'], 2);
      expect(importRes['tasksCount'], 2);
      expect(importRes['notesCount'], 2);
      expect(importRes['quizzesCount'], 2);
      expect(importRes['attemptsCount'], 2);

      // 安全恢复点文件已落盘且本身为合法 v3.0 JSON
      final rpPath = importRes['restorePointPath'] as String?;
      expect(rpPath, isNotNull);
      expect(await File(rpPath!).exists(), isTrue);
      final rpParsed = ScheduleDataValidator.parseAnyBackupJson(
        await File(rpPath).readAsString(),
      );
      expect(rpParsed.isV3, isTrue);

      // 校验目标库 8 表完整还原
      final restoredSemesters = await dstService.getSemesters();
      expect(restoredSemesters.length, 2);
      expect((await dstService.getTimeSlots(semesterId: sem2Id)).length, 4);
      expect((await dstService.getTimeSlots(semesterId: sem1Id)).length, 12);

      final restoredSelfSubj = await dstService.getSubject(unscheduledSubjId);
      expect(restoredSelfSubj, isNotNull);
      expect(restoredSelfSubj!.name, '考研政治自学');
      expect((await dstService.getNotesBySubject(unscheduledSubjId)).single.title, '马原核心概念');
      expect(
        (await dstService.getQuizQuestionsBySubject(unscheduledSubjId)).single.kind,
        QuizQuestionKind.flashcard,
      );
      final restoredSem2Tasks = await dstService.getTaskEvents(semesterId: sem2Id);
      expect(restoredSem2Tasks.single.title, '大学英语六级考试');
      expect(restoredSem2Tasks.single.subjectId, isNull);
    });

    test('v3.0 validator rejects broken foreign keys before mutating DB', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);
      await _seedFullSubjectTree(service);

      final brokenJson = jsonEncode({
        'version': '3.0',
        'semesters': [
          {
            'id': 'sem-1',
            'name': '测试学期',
            'semester_start': '2026-09-01T00:00:00.000',
          },
        ],
        'subjects': [],
        'courseNotes': [
          {
            'id': 'note-orphan',
            'subject_id': 'non-existent-subject',
            'title': '孤儿笔记',
            'markdown': '内容',
          },
        ],
      });

      await expectLater(
        () => service.importFromJson(brokenJson),
        throwsA(isA<Exception>()),
      );
      // 原有数据毫发无损
      expect((await service.getSubject('subj-algo'))?.name, '算法设计与分析');
    });

    test('legacy v2.0 backup remains importable safely and creates v3 restore point first', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);
      await _seedFullSubjectTree(service);

      final tempDir = await Directory.systemTemp.createTemp('simple_schedule_v2_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final legacyV2 = jsonEncode({
        'version': '2.0',
        'scheduleSets': [
          {
            'id': 'legacy-set-1',
            'name': '旧版课表集',
            'semesterStart': '2026-09-01T00:00:00.000',
            'sortOrder': 0,
          },
        ],
        'courses': [
          {
            'id': 'legacy-course-1',
            'name': '高等数学',
            'room': '教一 101',
            'teacher': '王老师',
            'day': 1,
            'startPeriod': 1,
            'duration': 2,
            'activeWeeks': [1, 2, 3, 4],
            'colorValue': 0xFF4CAF50,
            'note': '',
            'scheduleSetId': 'legacy-set-1',
          },
        ],
        'timeSlots': [
          {'period': 1, 'startTime': '08:00', 'endTime': '08:45'},
          {'period': 2, 'startTime': '08:55', 'endTime': '09:40'},
        ],
      });

      final res = await service.importFromJson(
        legacyV2,
        restorePointDirResolver: () async => tempDir.path,
      );
      expect(res['isV3'], isFalse);
      expect(res['coursesCount'], 1);
      expect(await File(res['restorePointPath'] as String).exists(), isTrue);

      final importedCourses = await service.getCoursesBySet('legacy-set-1');
      expect(importedCourses.length, 1);
      expect(importedCourses.single.name, '高等数学');
    });
  });

  group('P1-22: Atomic Windows legacy SQLite migration', () {
    Future<void> createRealLegacySqliteDb(String dbPath) async {
      final db = await databaseFactory.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: WorkspaceDatabaseSchema.version,
          onConfigure: DatabaseService.onConfigure,
          onCreate: DatabaseService.onCreate,
          onUpgrade: DatabaseService.onUpgrade,
          singleInstance: false,
        ),
      );
      await db.rawQuery('PRAGMA journal_mode = WAL');
      final svc = DatabaseService.withDatabase(db);
      final semId = (await svc.getSemesters()).single.id;
      await svc.upsertSubject(
        Subject(
          id: 'subj-wal-1',
          semesterId: semId,
          name: '操作系统（WAL 迁移测试）',
        ),
      );
      await svc.upsertCourseNote(
        CourseNote(
          id: 'note-wal-1',
          subjectId: 'subj-wal-1',
          title: '进程调度笔记',
          markdown: 'CFS 与时间片轮转',
        ),
      );
      await db.close();
    }

    test('migrates real WAL SQLite DB via VACUUM INTO without copying -shm', () async {
      final root = await Directory.systemTemp.createTemp('simple_schedule_p122_');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final legacyDir = Directory(p.join(root.path, 'legacy'))..createSync();
      final supportDir = Directory(p.join(root.path, 'appdata'))..createSync();
      final legacyPath = p.join(legacyDir.path, 'schedule.db');

      await createRealLegacySqliteDb(legacyPath);
      // 故意放置残留 -shm 文件，验证迁移绝不会将其拷贝到目标目录
      await File('$legacyPath-shm').writeAsBytes(const [1, 2, 3, 4]);

      final resolved = await DatabaseService.resolveDatabaseFilePath(
        forceWindowsMode: true,
        appSupportDirResolver: () async => supportDir.path,
        legacyDbDirResolver: () async => legacyDir.path,
      );

      expect(await File(resolved).exists(), isTrue);
      expect(await File('$resolved-shm').exists(), isFalse);

      final migratedDb = await databaseFactory.openDatabase(
        resolved,
        options: OpenDatabaseOptions(
          readOnly: true,
          singleInstance: false,
        ),
      );
      addTearDown(migratedDb.close);
      final integrity = await migratedDb.rawQuery('PRAGMA integrity_check');
      expect(integrity.single.values.first, 'ok');
      final migratedSvc = DatabaseService.withDatabase(migratedDb);
      expect((await migratedSvc.getSubject('subj-wal-1'))?.name, '操作系统（WAL 迁移测试）');
      expect((await migratedSvc.getNotesBySubject('subj-wal-1')).single.title, '进程调度笔记');
    });

    test('quarantines 0-byte or corrupted SQLite target and cleanly recovers from legacy DB', () async {
      final root = await Directory.systemTemp.createTemp('simple_schedule_corrupt_');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final legacyDir = Directory(p.join(root.path, 'legacy'))..createSync();
      final supportDir = Directory(p.join(root.path, 'appdata'))..createSync();
      final legacyPath = p.join(legacyDir.path, 'schedule.db');
      await createRealLegacySqliteDb(legacyPath);

      final targetDir = Directory(p.join(supportDir.path, 'databases'))
        ..createSync(recursive: true);
      final targetFile = File(p.join(targetDir.path, 'schedule.db'));
      // 写入带有 SQLite 魔术头但正文截断损坏的目标库文件
      await targetFile.writeAsBytes([
        ...utf8.encode('SQLite format 3\x00'),
        ...List<int>.filled(64, 0xFF),
      ]);

      final resolved = await DatabaseService.resolveDatabaseFilePath(
        forceWindowsMode: true,
        appSupportDirResolver: () async => supportDir.path,
        legacyDbDirResolver: () async => legacyDir.path,
      );

      // 损坏目标库已被重命名隔离
      final quarantined = targetDir
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).startsWith('schedule.db.corrupt.'))
          .toList();
      expect(quarantined.length, 1);

      // 目标库已从旧库完整恢复并通过完整性校验
      final recoveredDb = await databaseFactory.openDatabase(
        resolved,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      addTearDown(recoveredDb.close);
      final integrity = await recoveredDb.rawQuery('PRAGMA integrity_check');
      expect(integrity.single.values.first, 'ok');
      final svc = DatabaseService.withDatabase(recoveredDb);
      expect((await svc.getSubject('subj-wal-1'))?.name, '操作系统（WAL 迁移测试）');
    });
  });
}

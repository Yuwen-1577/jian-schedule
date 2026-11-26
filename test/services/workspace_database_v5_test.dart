import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/wakeup_bin_parser.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  Future<Database> openFreshV5Db() async {
    return databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: WorkspaceDatabaseSchema.version,
        onConfigure: DatabaseService.onConfigure,
        onCreate: DatabaseService.onCreate,
        onUpgrade: DatabaseService.onUpgrade,
      ),
    );
  }

  group('WorkspaceDatabase v5', () {
    test('migrates legacy v4 schema losslessly into v5 Subject + Slot model', () async {
      // 1. 先构造真实 v4 旧表结构与数据（同一门《数据结构》有两条排课）
      final db = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: 4,
          onConfigure: DatabaseService.onConfigure,
          onCreate: (db, version) async {
            await db.execute('''
              CREATE TABLE schedule_sets (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                semesterStart TEXT NOT NULL,
                sortOrder INTEGER DEFAULT 0
              )
            ''');
            await db.execute('''
              CREATE TABLE courses (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                room TEXT DEFAULT '',
                teacher TEXT DEFAULT '',
                day INTEGER NOT NULL,
                startPeriod INTEGER NOT NULL,
                duration INTEGER DEFAULT 2,
                startWeek INTEGER DEFAULT 1,
                endWeek INTEGER DEFAULT 20,
                weekType INTEGER DEFAULT 0,
                activeWeeks TEXT DEFAULT '[]',
                colorValue INTEGER DEFAULT 0xFF4CAF50,
                note TEXT DEFAULT '',
                scheduleSetId TEXT DEFAULT '',
                reminderMinutesBefore INTEGER DEFAULT 15
              )
            ''');
            await db.execute('''
              CREATE TABLE time_slots (
                period INTEGER PRIMARY KEY,
                startTime TEXT NOT NULL,
                endTime TEXT NOT NULL
              )
            ''');
            await db.insert('schedule_sets', {
              'id': 'set-old-1',
              'name': '大一下',
              'semesterStart': '2026-03-02T00:00:00.000',
              'sortOrder': 0,
            });
            await db.insert('time_slots', {
              'period': 1,
              'startTime': '08:00',
              'endTime': '08:45',
            });
            await db.insert('time_slots', {
              'period': 2,
              'startTime': '08:55',
              'endTime': '09:40',
            });
            await db.insert('courses', {
              'id': 'legacy-slot-1',
              'name': '数据结构',
              'room': 'A201',
              'teacher': '马老师',
              'day': 1,
              'startPeriod': 1,
              'duration': 2,
              'activeWeeks': jsonEncode([1, 2, 3, 4]),
              'colorValue': 0xFF2196F3,
              'note': '核心专业课',
              'scheduleSetId': 'set-old-1',
              'reminderMinutesBefore': 15,
            });
            await db.insert('courses', {
              'id': 'legacy-slot-2',
              'name': '数据结构',
              'room': 'B302',
              'teacher': '马老师',
              'day': 3,
              'startPeriod': 1,
              'duration': 2,
              'activeWeeks': jsonEncode([2, 4]),
              'colorValue': 0xFF2196F3,
              'note': '',
              'scheduleSetId': 'set-old-1',
              'reminderMinutesBefore': 10,
            });
          },
        ),
      );

      // 2. 在同一内存库执行 v4 -> v5 迁移
      await DatabaseService.onUpgrade(db, 4, WorkspaceDatabaseSchema.version);
      final service = DatabaseService.withDatabase(db);

      final semesters = await service.getSemesters();
      expect(semesters.length, 1);
      expect(semesters.first.id, 'set-old-1');
      expect(semesters.first.name, '大一下');

      // 同名课程已归并为 1 个 Subject + 2 个 ScheduleSlot
      final subjects = await service.getSubjectsBySemester('set-old-1');
      expect(subjects.length, 1);
      expect(subjects.first.name, '数据结构');
      expect(subjects.first.teacher, '马老师');

      final slots = await service.getScheduleSlotsBySubject(subjects.first.id);
      expect(slots.length, 2);
      expect(slots.map((s) => s.id).toSet(), {'legacy-slot-1', 'legacy-slot-2'});

      // 兼容投影接口可直接读出两条 Course 且携带 subjectId
      final projected = await service.getCoursesBySet('set-old-1');
      expect(projected.length, 2);
      expect(projected.every((c) => c.subjectId == subjects.first.id), isTrue);

      // 学期时间段完整迁移
      final timeSlots = await service.getTimeSlots(semesterId: 'set-old-1');
      expect(timeSlots.length, 2);
      expect(timeSlots.first.startTime, '08:00');

      // 旧表已被清理
      final oldTables = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name IN ('courses', 'schedule_sets', 'time_slots')",
      );
      expect(oldTables, isEmpty);

      await db.close();
    });

    test('supports subject-centric tasks, markdown notes, quiz bank & protects notes on slot delete', () async {
      final db = await openFreshV5Db();
      final service = DatabaseService.withDatabase(db);
      final semId = (await service.getSemesters()).first.id;

      // 通过兼容接口新增一门课
      final course = Course(
        id: 'slot-os-1',
        name: '操作系统',
        room: '厚德楼C101',
        teacher: '王老师',
        day: 2,
        startPeriod: 3,
        duration: 2,
        activeWeeks: const [1, 2, 3],
        scheduleSetId: semId,
      );
      await service.insertCourse(course);

      final subject = (await service.getSubjectsBySemester(semId)).single;

      // 挂 DDL & 考试
      await service.upsertTaskEvent(
        TaskEvent(
          id: 'task-1',
          semesterId: semId,
          subjectId: subject.id,
          kind: TaskEventKind.exam,
          title: '操作系统期末考试',
          dueAt: DateTime(2027, 1, 12, 9, 0),
          location: '厚德楼A101',
        ),
      );
      final tasks = await service.getTaskEvents(
        semesterId: semId,
        subjectId: subject.id,
      );
      expect(tasks.length, 1);
      expect(tasks.first.kind, TaskEventKind.exam);

      // 挂 Markdown 速记（测试置顶优先排序）
      await service.upsertCourseNote(
        CourseNote(
          id: 'note-1',
          subjectId: subject.id,
          title: '第3章 进程调度',
          markdown: '# 调度算法\n- RR\n- MLFQ',
          isPinned: false,
        ),
      );
      await service.upsertCourseNote(
        CourseNote(
          id: 'note-2',
          subjectId: subject.id,
          title: '期末重点汇总',
          markdown: '死锁四个必要条件',
          isPinned: true,
        ),
      );
      final notes = await service.getNotesBySubject(subject.id);
      expect(notes.map((n) => n.id).toList(), ['note-2', 'note-1']);

      // 挂题库（客观题 + 闪卡）并记录错题
      await service.insertQuizQuestions([
        QuizQuestion(
          id: 'q-1',
          subjectId: subject.id,
          chapter: '第三章',
          kind: QuizQuestionKind.single,
          stem: '下列哪项不是死锁的必要条件？',
          options: const {'A': '互斥', 'B': '可剥夺', 'C': '循环等待'},
          answer: 'B',
        ),
        QuizQuestion(
          id: 'q-2',
          subjectId: subject.id,
          chapter: '第三章',
          kind: QuizQuestionKind.flashcard,
          stem: '简述银行家算法核心思想',
          answer: '在分配资源前先检查系统是否处于安全状态。',
        ),
      ]);
      await service.recordQuizAttempt(questionId: 'q-1', correct: false);
      await service.recordQuizAttempt(questionId: 'q-2', correct: true);

      final wrongOnly = await service.getQuizQuestionsBySubject(
        subject.id,
        wrongOnly: true,
      );
      expect(wrongOnly.map((q) => q.id).toList(), ['q-1']);

      // 删除唯一的排课节次后，因为课程下仍有笔记/题库/考试，Subject 必须保留不被误删！
      await service.deleteCourse('slot-os-1');
      expect(await service.getCoursesBySet(semId), isEmpty);
      expect(await service.getSubject(subject.id), isNotNull);

      await db.close();
    });

    test('supports account claiming, dirty topological sync & LWW conflict merge', () async {
      final db = await openFreshV5Db();
      final service = DatabaseService.withDatabase(db);
      final semId = (await service.getSemesters()).first.id;

      // 游客态写入课程
      final t1 = DateTime.utc(2026, 11, 27, 1, 0, 0);
      final subject = Subject(
        id: 'subj-sync-1',
        semesterId: semId,
        name: '编译原理',
        teacher: '林老师',
        sync: SyncMetadata.now(clock: t1),
      );
      await service.upsertSubject(subject);

      // 登录账号后认领所有本地未归属数据
      final claimed = await service.claimLocalDataForOwner(
        'uid-yuwen',
        clock: DateTime.utc(2026, 11, 27, 1, 5, 0),
      );
      expect(claimed, greaterThan(0));
      expect(await service.getCurrentOwnerId(), 'uid-yuwen');

      // 收集脏变更集：必须严格按 semesters -> semester_time_slots -> subjects 拓扑序
      final dirty = await service.collectDirtyChanges(ownerId: 'uid-yuwen');
      expect(dirty.isEmpty, isFalse);
      final tableOrder = dirty.tables.keys.toList();
      expect(
        tableOrder.indexOf('semesters'),
        lessThan(tableOrder.indexOf('subjects')),
      );

      // 模拟服务端确认落库后清脏
      final ackIds = dirty.tables.map(
        (table, rows) =>
            MapEntry(table, rows.map((r) => r['id'] as String).toList()),
      );
      await service.markRowsSynced(ackIds);
      expect(
        (await service.collectDirtyChanges(ownerId: 'uid-yuwen')).isEmpty,
        isTrue,
      );

      // 本地离线修改 subject（标记 dirty，时间 = T_local_new）
      final localNewTime = DateTime.now().toUtc().add(const Duration(minutes: 5));
      await db.update(
        'subjects',
        {
          'teacher': '本地最新教师',
          'updated_at': localNewTime.toIso8601String(),
          'sync_status': SyncStatus.dirty.code,
        },
        where: 'id = ?',
        whereArgs: ['subj-sync-1'],
      );

      // 1) 服务端发来一条更旧的远端版本 -> LWW 保护本地脏修改不被覆盖
      final olderRemote = localNewTime.subtract(const Duration(minutes: 2));
      await service.applyRemoteChanges({
        'subjects': [
          {
            'id': 'subj-sync-1',
            'owner_id': 'uid-yuwen',
            'semester_id': semId,
            'name': '编译原理',
            'teacher': '旧远端教师',
            'color_value': 0xFF4CAF50,
            'note': '',
            'created_at': t1.toIso8601String(),
            'updated_at': olderRemote.toIso8601String(),
            'deleted_at': null,
          },
        ],
      });
      expect((await service.getSubject('subj-sync-1'))?.teacher, '本地最新教师');

      // 2) 服务端发来一条更新的远端版本 -> 合并覆盖并置为 synced
      final newerRemote = localNewTime.add(const Duration(minutes: 2));
      await service.applyRemoteChanges({
        'subjects': [
          {
            'id': 'subj-sync-1',
            'owner_id': 'uid-yuwen',
            'semester_id': semId,
            'name': '编译原理（进阶）',
            'teacher': '远端最新教师',
            'color_value': 0xFF4CAF50,
            'note': '已同步',
            'created_at': t1.toIso8601String(),
            'updated_at': newerRemote.toIso8601String(),
            'deleted_at': null,
          },
        ],
      });
      final merged = await service.getSubject('subj-sync-1');
      expect(merged?.name, '编译原理（进阶）');
      expect(merged?.teacher, '远端最新教师');
      expect(merged?.sync.syncStatus, SyncStatus.synced);

      await db.close();
    });

    test('imports WakeUp .bin as an isolated new semester without touching existing data', () async {
      final db = await openFreshV5Db();
      final service = DatabaseService.withDatabase(db);
      final originalSem = (await service.getSemesters()).single;

      await service.insertCourse(
        Course(
          id: 'existing-course-1',
          name: '高等数学',
          day: 1,
          startPeriod: 1,
          activeWeeks: const [1, 2],
          scheduleSetId: originalSem.id,
        ),
      );

      final binText = [
        jsonEncode({'courseLen': 50}),
        jsonEncode([
          {'node': 1, 'startTime': '08:00', 'endTime': '08:50'},
          {'node': 2, 'startTime': '09:00', 'endTime': '09:50'},
          {'node': 3, 'startTime': '10:10', 'endTime': '11:00'},
          {'node': 4, 'startTime': '11:10', 'endTime': '12:00'},
        ]),
        jsonEncode({
          'tableName': '大二上',
          'startDate': '2026-8-31',
          'maxWeek': 16,
        }),
        jsonEncode([
          {'id': 1, 'courseName': '离散数学', 'color': '#ff673ab7'},
        ]),
        jsonEncode([
          {
            'id': 1,
            'day': 4,
            'startNode': 1,
            'startWeek': 1,
            'endWeek': 16,
            'step': 1,
            'room': 'A102',
            'teacher': '杨老师',
            'ownTime': false,
          },
        ]),
      ].join('\n');

      final parsed = WakeupBinParser.parseText(binText);
      final importedSem = await service.importWakeupResult(parsed);

      // 原学期与新学期并存且作息独立
      final allSemesters = await service.getSemesters();
      expect(allSemesters.length, 2);
      expect((await service.getCoursesBySet(originalSem.id)).length, 1);
      expect((await service.getTimeSlots(semesterId: originalSem.id)).length, 12);

      expect((await service.getCoursesBySet(importedSem.id)).length, 1);
      expect((await service.getTimeSlots(semesterId: importedSem.id)).length, 4);

      await db.close();
    });
  });
}

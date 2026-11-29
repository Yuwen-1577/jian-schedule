import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../models/course.dart';
import '../models/schedule_set.dart';
import '../models/time_slot.dart';
import '../models/workspace/workspace_models.dart';
import '../utils/constants.dart';
import 'database_schema.dart';
import 'schedule_data_validator.dart';
import 'wakeup_bin_parser.dart';

/// 本地优先（Local-First）数据库服务（SQLite Schema v5）。
///
/// 底层采用单数据源的 v5 同步表结构（`semesters` / `subjects` / `schedule_slots` /
/// `semester_time_slots` / `task_events` / `course_notes` / `quiz_questions` /
/// `quiz_attempts` + `sync_meta`），同时保留面向现有 UI 与小部件的 `Course` 投影接口，
/// 并内置账号数据认领与增量云同步原语。
class DatabaseService {
  static Database? _sharedDatabase;
  static final DatabaseService _instance = DatabaseService._internal();

  factory DatabaseService() => _instance;
  DatabaseService._internal() : _injectedDb = null;

  /// 测试专用构造：直接注入内存 SQLite 数据库，不触碰本机磁盘。
  @visibleForTesting
  DatabaseService.withDatabase(Database db) : _injectedDb = db;

  final Database? _injectedDb;
  Future<Database>? _initDbFuture;

  Future<Database> get database async {
    if (_injectedDb != null) return _injectedDb;
    if (_sharedDatabase != null) return _sharedDatabase!;
    _initDbFuture ??= _initDatabase();
    _sharedDatabase = await _initDbFuture!;
    return _sharedDatabase!;
  }

  Future<Database> _initDatabase() async {
    final path = await resolveDatabaseFilePath();
    return openDatabase(
      path,
      version: WorkspaceDatabaseSchema.version,
      onConfigure: onConfigure,
      onCreate: onCreate,
      onUpgrade: onUpgrade,
    );
  }

  /// 解析跨平台安全持久化数据库路径：
  /// - Android：沿用标准 `getDatabasesPath()/schedule.db`；
  /// - Windows（非测试环境）：落盘到 `%APPDATA%\...\schedule.db`（`getApplicationSupportDirectory`），
  ///   避免独立 Release `.exe` 在只读安装目录或不同工作目录启动时丢失数据，
  ///   并自动一次性迁移旧版 `.dart_tool/sqflite_common_ffi/databases/schedule.db`。
  @visibleForTesting
  static Future<String> resolveDatabaseFilePath({
    Future<String> Function()? appSupportDirResolver,
    Future<String> Function()? legacyDbDirResolver,
    bool? forceWindowsMode,
  }) async {
    final isWindowsApp =
        forceWindowsMode ??
        (Platform.isWindows && !Platform.environment.containsKey('FLUTTER_TEST'));
    if (!isWindowsApp) {
      final dbPath = await (legacyDbDirResolver ?? getDatabasesPath)();
      return join(dbPath, 'schedule.db');
    }

    final supportDirPath =
        await (appSupportDirResolver ??
            () async => (await getApplicationSupportDirectory()).path)();
    final dbDir = Directory(join(supportDirPath, 'databases'));
    if (!await dbDir.exists()) {
      await dbDir.create(recursive: true);
    }
    final targetPath = join(dbDir.path, 'schedule.db');
    final targetFile = File(targetPath);

    if (!await targetFile.exists()) {
      try {
        final legacyDir = await (legacyDbDirResolver ?? getDatabasesPath)();
        final legacyFile = File(join(legacyDir, 'schedule.db'));
        if (legacyFile.path != targetFile.path && await legacyFile.exists()) {
          await legacyFile.copy(targetPath);
          for (final suffix in const ['-wal', '-shm']) {
            final sidecar = File('${legacyFile.path}$suffix');
            if (await sidecar.exists()) {
              await sidecar.copy('$targetPath$suffix');
            }
          }
          debugPrint('Migrated Windows SQLite database to $targetPath');
        }
      } catch (e) {
        debugPrint('Legacy Windows DB migration skipped: $e');
      }
    }
    return targetPath;
  }

  @visibleForTesting
  static Future<void> onConfigure(Database db) async {
    await db.execute('PRAGMA foreign_keys = ON');
  }

  @visibleForTesting
  static Future<void> onCreate(Database db, int version) async {
    await WorkspaceDatabaseSchema.createV5Tables(db);
    await WorkspaceDatabaseSchema.seedDefaultWorkspace(db);
  }

  @visibleForTesting
  static Future<void> onUpgrade(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    if (oldVersion < 2) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS schedule_sets (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          semesterStart TEXT NOT NULL,
          sortOrder INTEGER DEFAULT 0
        )
      ''');
      await db.insert('schedule_sets', {
        'id': defaultSetId,
        'name': '我的课表',
        'semesterStart': defaultSemesterStart.toIso8601String(),
        'sortOrder': 0,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      await _addColumnIfMissing(
        db,
        'courses',
        'scheduleSetId',
        "TEXT DEFAULT ''",
      );
      await db.update('courses', {'scheduleSetId': defaultSetId});
    }
    if (oldVersion < 3) {
      await _addColumnIfMissing(
        db,
        'courses',
        'reminderMinutesBefore',
        'INTEGER DEFAULT 15',
      );
    }
    if (oldVersion < 4) {
      await _addColumnIfMissing(
        db,
        'courses',
        'activeWeeks',
        "TEXT DEFAULT '[]'",
      );
    }
    if (oldVersion < 5) {
      await WorkspaceDatabaseSchema.migrateFromLegacyV4(db);
    }
  }

  static Future<void> _addColumnIfMissing(
    Database db,
    String table,
    String column,
    String definition,
  ) async {
    final cols = await db.rawQuery('PRAGMA table_info($table)');
    if (cols.any((c) => c['name'] == column)) return;
    await db.execute('ALTER TABLE $table ADD COLUMN $column $definition');
  }

  // ============ 云端账号与增量同步原语 ============

  Future<String?> getSyncMeta(String key) async {
    final db = await database;
    final rows = await db.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  Future<void> setSyncMeta(String key, String value) async {
    final db = await database;
    await db.insert('sync_meta', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<String?> getCurrentOwnerId() => getSyncMeta('current_owner_id');

  /// 用户首次登录账号后，将本机所有未归属（`owner_id IS NULL`）游客数据认领到该账号并标脏，准备上云。
  Future<int> claimLocalDataForOwner(String ownerId, {DateTime? clock}) async {
    final db = await database;
    final nowIso = (clock ?? DateTime.now()).toUtc().toIso8601String();
    var updatedTotal = 0;

    await db.transaction((txn) async {
      for (final table in WorkspaceDatabaseSchema.syncableTables) {
        final count = await txn.update(
          table,
          {
            'owner_id': ownerId,
            'updated_at': nowIso,
            'sync_status': SyncStatus.dirty.code,
          },
          where: 'owner_id IS NULL',
        );
        updatedTotal += count;
      }
      await txn.insert('sync_meta', {
        'key': 'current_owner_id',
        'value': ownerId,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });

    return updatedTotal;
  }

  /// 按外键父→子拓扑顺序收集所有待推送至服务器的本地脏记录（含软删除墓碑）。
  Future<SyncChangeSet> collectDirtyChanges({String? ownerId}) async {
    final db = await database;
    final tables = <String, List<Map<String, dynamic>>>{};

    for (final table in WorkspaceDatabaseSchema.syncableTables) {
      final rows = ownerId == null
          ? await db.query(
              table,
              where: 'sync_status = ?',
              whereArgs: [SyncStatus.dirty.code],
            )
          : await db.query(
              table,
              where: 'sync_status = ? AND (owner_id = ? OR owner_id IS NULL)',
              whereArgs: [SyncStatus.dirty.code, ownerId],
            );
      if (rows.isNotEmpty) {
        tables[table] = rows.map((row) {
          final map = Map<String, dynamic>.from(row);
          map.remove('sync_status');
          return map;
        }).toList();
      }
    }

    return SyncChangeSet(tables: tables, generatedAt: DateTime.now().toUtc());
  }

  /// 服务器确认落库后批量清除脏标记。
  Future<void> markRowsSynced(Map<String, List<String>> idsByTable) async {
    final db = await database;
    await db.transaction((txn) async {
      for (final entry in idsByTable.entries) {
        if (!WorkspaceDatabaseSchema.syncableTables.contains(entry.key)) {
          continue;
        }
        if (entry.value.isEmpty) continue;
        final placeholders = List.filled(entry.value.length, '?').join(',');
        await txn.rawUpdate(
          'UPDATE ${entry.key} SET sync_status = ? WHERE id IN ($placeholders)',
          [SyncStatus.synced.code, ...entry.value],
        );
      }
    });
  }

  /// 应用服务端下发的增量变更，按父→子外键拓扑顺序执行 Last-Write-Wins（UTC `updated_at`）合并。
  Future<int> applyRemoteChanges(
    Map<String, List<Map<String, dynamic>>> remoteTables,
  ) async {
    final db = await database;
    var appliedCount = 0;

    await db.transaction((txn) async {
      for (final table in WorkspaceDatabaseSchema.syncableTables) {
        final rows = remoteTables[table];
        if (rows == null || rows.isEmpty) continue;

        for (final rawRow in rows) {
          final id = rawRow['id'] as String?;
          if (id == null || id.isEmpty) continue;
          final remoteUpdated = DateTime.tryParse(
            rawRow['updated_at'] as String? ?? '',
          )?.toUtc();

          final existing = await txn.query(
            table,
            columns: ['updated_at', 'sync_status'],
            where: 'id = ?',
            whereArgs: [id],
            limit: 1,
          );

          var shouldApply = true;
          if (existing.isNotEmpty) {
            final localUpdated = DateTime.tryParse(
              existing.first['updated_at'] as String? ?? '',
            )?.toUtc();
            final localDirty =
                (existing.first['sync_status'] as int? ?? 0) ==
                SyncStatus.dirty.code;
            if (localDirty &&
                localUpdated != null &&
                (remoteUpdated == null ||
                    localUpdated.isAfter(remoteUpdated))) {
              // 本地存在更新的未同步修改，不覆盖
              shouldApply = false;
            }
          }

          if (shouldApply) {
            final normalized = WorkspaceDatabaseSchema.normalizeRemoteRow(
              table,
              rawRow,
            );
            await txn.insert(
              table,
              normalized,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            appliedCount++;
          }
        }
      }
    });

    return appliedCount;
  }

  // ============ v3 工作台领域 CRUD ============

  Future<List<Semester>> getSemesters() async {
    final db = await database;
    final rows = await db.query(
      'semesters',
      where: 'deleted_at IS NULL',
      orderBy: 'sort_order ASC, created_at ASC',
    );
    return rows.map(Semester.fromMap).toList();
  }

  Future<Semester?> getSemester(String id) async {
    final db = await database;
    final rows = await db.query(
      'semesters',
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : Semester.fromMap(rows.first);
  }

  Future<void> upsertSemester(Semester semester) async {
    final db = await database;
    final ownerId = semester.sync.ownerId ?? await getCurrentOwnerId();
    final updated = semester.copyWith(
      sync: semester.sync.markDirty(ownerId: ownerId),
    );
    await db.insert(
      'semesters',
      updated.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> softDeleteSemester(String semesterId) async {
    final db = await database;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await db.transaction((txn) async {
      await _softDeleteSemesterInTxn(txn, semesterId, nowIso);
    });
  }

  Future<void> _softDeleteSemesterInTxn(
    Transaction txn,
    String semesterId,
    String nowIso,
  ) async {
    final subjects = await txn.query(
      'subjects',
      columns: ['id'],
      where: 'semester_id = ? AND deleted_at IS NULL',
      whereArgs: [semesterId],
    );
    for (final row in subjects) {
      await _softDeleteSubjectInTxn(txn, row['id'] as String, nowIso);
    }
    await txn.update(
      'task_events',
      {
        'deleted_at': nowIso,
        'updated_at': nowIso,
        'sync_status': SyncStatus.dirty.code,
      },
      where: 'semester_id = ? AND deleted_at IS NULL',
      whereArgs: [semesterId],
    );
    await txn.update(
      'semester_time_slots',
      {
        'deleted_at': nowIso,
        'updated_at': nowIso,
        'sync_status': SyncStatus.dirty.code,
      },
      where: 'semester_id = ? AND deleted_at IS NULL',
      whereArgs: [semesterId],
    );
    await txn.update(
      'semesters',
      {
        'deleted_at': nowIso,
        'updated_at': nowIso,
        'sync_status': SyncStatus.dirty.code,
      },
      where: 'id = ?',
      whereArgs: [semesterId],
    );
  }

  Future<List<Subject>> getSubjectsBySemester(String semesterId) async {
    final db = await database;
    final rows = await db.query(
      'subjects',
      where: 'semester_id = ? AND deleted_at IS NULL',
      whereArgs: [semesterId],
      orderBy: 'name ASC',
    );
    return rows.map(Subject.fromMap).toList();
  }

  /// 一次聚合查询获取指定学期下每门课程的排课数、未完成 DDL 数、笔记数、题量与错题数，避免 N+1 查询。
  Future<Map<String, Map<String, int>>> getSubjectStatsBySemester(
    String semesterId,
  ) async {
    final db = await database;
    final rows = await db.rawQuery(
      '''
      SELECT
        s.id AS subject_id,
        (SELECT COUNT(*) FROM schedule_slots sl WHERE sl.subject_id = s.id AND sl.deleted_at IS NULL) AS slot_count,
        (SELECT COUNT(*) FROM task_events t WHERE t.subject_id = s.id AND t.deleted_at IS NULL AND t.is_done = 0) AS pending_task_count,
        (SELECT COUNT(*) FROM course_notes n WHERE n.subject_id = s.id AND n.deleted_at IS NULL) AS note_count,
        (SELECT COUNT(*) FROM quiz_questions q WHERE q.subject_id = s.id AND q.deleted_at IS NULL) AS quiz_count,
        (SELECT COUNT(*) FROM quiz_questions q
           INNER JOIN quiz_attempts a ON a.question_id = q.id AND a.deleted_at IS NULL
           WHERE q.subject_id = s.id AND q.deleted_at IS NULL AND a.is_wrong = 1) AS wrong_quiz_count
      FROM subjects s
      WHERE s.semester_id = ? AND s.deleted_at IS NULL
      ''',
      [semesterId],
    );
    return {
      for (final row in rows)
        row['subject_id'] as String: {
          'slotCount': (row['slot_count'] as int?) ?? 0,
          'pendingTaskCount': (row['pending_task_count'] as int?) ?? 0,
          'noteCount': (row['note_count'] as int?) ?? 0,
          'quizCount': (row['quiz_count'] as int?) ?? 0,
          'wrongQuizCount': (row['wrong_quiz_count'] as int?) ?? 0,
        },
    };
  }

  Future<Subject?> getSubject(String id) async {
    final db = await database;
    final rows = await db.query(
      'subjects',
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : Subject.fromMap(rows.first);
  }

  Future<void> upsertSubject(Subject subject) async {
    final db = await database;
    final ownerId = subject.sync.ownerId ?? await getCurrentOwnerId();
    final updated = subject.copyWith(
      sync: subject.sync.markDirty(ownerId: ownerId),
    );
    await db.insert(
      'subjects',
      updated.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> softDeleteSubject(String subjectId) async {
    final db = await database;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await db.transaction((txn) async {
      await _softDeleteSubjectInTxn(txn, subjectId, nowIso);
    });
  }

  Future<void> _softDeleteSubjectInTxn(
    Transaction txn,
    String subjectId,
    String nowIso,
  ) async {
    final dirtyDelete = {
      'deleted_at': nowIso,
      'updated_at': nowIso,
      'sync_status': SyncStatus.dirty.code,
    };
    await txn.update(
      'schedule_slots',
      dirtyDelete,
      where: 'subject_id = ? AND deleted_at IS NULL',
      whereArgs: [subjectId],
    );
    await txn.update(
      'course_notes',
      dirtyDelete,
      where: 'subject_id = ? AND deleted_at IS NULL',
      whereArgs: [subjectId],
    );
    final questions = await txn.query(
      'quiz_questions',
      columns: ['id'],
      where: 'subject_id = ? AND deleted_at IS NULL',
      whereArgs: [subjectId],
    );
    for (final q in questions) {
      await txn.update(
        'quiz_attempts',
        dirtyDelete,
        where: 'question_id = ? AND deleted_at IS NULL',
        whereArgs: [q['id']],
      );
    }
    await txn.update(
      'quiz_questions',
      dirtyDelete,
      where: 'subject_id = ? AND deleted_at IS NULL',
      whereArgs: [subjectId],
    );
    await txn.update(
      'task_events',
      {
        'subject_id': null,
        'updated_at': nowIso,
        'sync_status': SyncStatus.dirty.code,
      },
      where: 'subject_id = ? AND deleted_at IS NULL',
      whereArgs: [subjectId],
    );
    await txn.update(
      'subjects',
      dirtyDelete,
      where: 'id = ?',
      whereArgs: [subjectId],
    );
  }

  Future<List<ScheduleSlot>> getScheduleSlotsBySubject(String subjectId) async {
    final db = await database;
    final rows = await db.query(
      'schedule_slots',
      where: 'subject_id = ? AND deleted_at IS NULL',
      whereArgs: [subjectId],
      orderBy: 'day ASC, start_period ASC',
    );
    return rows.map(ScheduleSlot.fromMap).toList();
  }

  Future<void> upsertScheduleSlot(ScheduleSlot slot) async {
    final db = await database;
    final ownerId = slot.sync.ownerId ?? await getCurrentOwnerId();
    final updated = slot.copyWith(sync: slot.sync.markDirty(ownerId: ownerId));
    await db.insert(
      'schedule_slots',
      updated.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> softDeleteScheduleSlot(String slotId) async {
    final db = await database;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await db.update(
      'schedule_slots',
      {
        'deleted_at': nowIso,
        'updated_at': nowIso,
        'sync_status': SyncStatus.dirty.code,
      },
      where: 'id = ?',
      whereArgs: [slotId],
    );
  }

  // ---- DDL 与考试 ----

  Future<List<TaskEvent>> getTaskEvents({
    required String semesterId,
    String? subjectId,
    bool includeDone = true,
  }) async {
    final db = await database;
    final whereParts = <String>['semester_id = ?', 'deleted_at IS NULL'];
    final args = <Object?>[semesterId];
    if (subjectId != null) {
      whereParts.add('subject_id = ?');
      args.add(subjectId);
    }
    if (!includeDone) {
      whereParts.add('is_done = 0');
    }
    final rows = await db.query(
      'task_events',
      where: whereParts.join(' AND '),
      whereArgs: args,
      orderBy: 'is_done ASC, due_at ASC',
    );
    return rows.map(TaskEvent.fromMap).toList();
  }

  Future<void> upsertTaskEvent(TaskEvent event) async {
    final db = await database;
    final ownerId = event.sync.ownerId ?? await getCurrentOwnerId();
    final updated = event.copyWith(
      sync: event.sync.markDirty(ownerId: ownerId),
    );
    await db.insert(
      'task_events',
      updated.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> softDeleteTaskEvent(String id) async {
    final db = await database;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await db.update(
      'task_events',
      {
        'deleted_at': nowIso,
        'updated_at': nowIso,
        'sync_status': SyncStatus.dirty.code,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  // ---- 课程 Markdown 笔记 ----

  Future<List<CourseNote>> getNotesBySubject(String subjectId) async {
    final db = await database;
    final rows = await db.query(
      'course_notes',
      where: 'subject_id = ? AND deleted_at IS NULL',
      whereArgs: [subjectId],
      orderBy: 'is_pinned DESC, updated_at DESC',
    );
    return rows.map(CourseNote.fromMap).toList();
  }

  Future<List<CourseNote>> getNotesBySemester(String semesterId) async {
    final db = await database;
    final rows = await db.rawQuery(
      '''
      SELECT n.* FROM course_notes n
      INNER JOIN subjects s ON n.subject_id = s.id
      WHERE s.semester_id = ? AND n.deleted_at IS NULL AND s.deleted_at IS NULL
      ORDER BY n.is_pinned DESC, n.updated_at DESC
      ''',
      [semesterId],
    );
    return rows.map(CourseNote.fromMap).toList();
  }

  Future<void> upsertCourseNote(CourseNote note) async {
    final db = await database;
    final ownerId = note.sync.ownerId ?? await getCurrentOwnerId();
    final updated = note.copyWith(sync: note.sync.markDirty(ownerId: ownerId));
    await db.insert(
      'course_notes',
      updated.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> softDeleteCourseNote(String id) async {
    final db = await database;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await db.update(
      'course_notes',
      {
        'deleted_at': nowIso,
        'updated_at': nowIso,
        'sync_status': SyncStatus.dirty.code,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  // ---- 课程题库与错题本 ----

  Future<List<QuizQuestion>> getQuizQuestionsBySubject(
    String subjectId, {
    String? chapter,
    bool wrongOnly = false,
  }) async {
    final db = await database;
    if (wrongOnly) {
      final rows = await db.rawQuery(
        '''
        SELECT q.* FROM quiz_questions q
        INNER JOIN quiz_attempts a ON a.question_id = q.id AND a.deleted_at IS NULL
        WHERE q.subject_id = ? AND q.deleted_at IS NULL AND a.is_wrong = 1
        ${chapter != null ? 'AND q.chapter = ?' : ''}
        ORDER BY a.last_reviewed_at DESC
        ''',
        chapter != null ? [subjectId, chapter] : [subjectId],
      );
      return rows.map(QuizQuestion.fromMap).toList();
    }
    final where = chapter != null
        ? 'subject_id = ? AND chapter = ? AND deleted_at IS NULL'
        : 'subject_id = ? AND deleted_at IS NULL';
    final args = chapter != null ? [subjectId, chapter] : [subjectId];
    final rows = await db.query(
      'quiz_questions',
      where: where,
      whereArgs: args,
      orderBy: 'chapter ASC, created_at ASC',
    );
    return rows.map(QuizQuestion.fromMap).toList();
  }

  Future<void> insertQuizQuestions(List<QuizQuestion> questions) async {
    if (questions.isEmpty) return;
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final q in questions) {
        final updated = q.copyWith(
          sync: q.sync.markDirty(ownerId: q.sync.ownerId ?? ownerId),
        );
        batch.insert(
          'quiz_questions',
          updated.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> recordQuizAttempt({
    required String questionId,
    required bool correct,
    DateTime? clock,
  }) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final existing = await db.query(
      'quiz_attempts',
      where: 'question_id = ? AND deleted_at IS NULL',
      whereArgs: [questionId],
      limit: 1,
    );
    final QuizAttempt next;
    if (existing.isEmpty) {
      final now = (clock ?? DateTime.now()).toUtc();
      next = QuizAttempt(
        questionId: questionId,
        isWrong: !correct,
        wrongCount: correct ? 0 : 1,
        correctCount: correct ? 1 : 0,
        lastReviewedAt: now,
        sync: SyncMetadata.now(ownerId: ownerId, clock: now),
      );
    } else {
      final current = QuizAttempt.fromMap(existing.first);
      next = current.recordResult(correct: correct, clock: clock);
    }
    await db.insert(
      'quiz_attempts',
      next.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // ============ 原生 WakeUp .bin 导入（独立新建学期，不破坏旧数据） ============

  Future<Semester> importWakeupResult(WakeupBinImportResult result) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final existingSemesters = await getSemesters();
    final nextSortOrder = existingSemesters.isEmpty
        ? 0
        : existingSemesters
                  .map((s) => s.sortOrder)
                  .reduce((a, b) => a > b ? a : b) +
              1;

    final semester = result.semester.copyWith(
      sortOrder: nextSortOrder,
      sync: result.semester.sync.markDirty(ownerId: ownerId),
    );

    await db.transaction((txn) async {
      await txn.insert(
        'semesters',
        semester.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      for (final slot in result.timeSlots) {
        await txn.insert(
          'semester_time_slots',
          SemesterTimeSlot(
            id: slot.id,
            semesterId: semester.id,
            period: slot.period,
            startTime: slot.startTime,
            endTime: slot.endTime,
            sync: slot.sync.markDirty(ownerId: ownerId),
          ).toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      for (final subject in result.subjects) {
        await txn.insert(
          'subjects',
          subject
              .copyWith(
                semesterId: semester.id,
                sync: subject.sync.markDirty(ownerId: ownerId),
              )
              .toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      for (final scheduleSlot in result.slots) {
        await txn.insert(
          'schedule_slots',
          scheduleSlot
              .copyWith(sync: scheduleSlot.sync.markDirty(ownerId: ownerId))
              .toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });

    return semester;
  }

  // ============ 向下兼容投影接口（供现有课表网格 / 小部件 / 通知平滑过渡） ============

  Future<List<ScheduleSet>> getScheduleSets() async {
    final semesters = await getSemesters();
    return semesters
        .map(
          (s) => ScheduleSet(
            id: s.id,
            name: s.name,
            semesterStart: s.semesterStart,
            sortOrder: s.sortOrder,
          ),
        )
        .toList();
  }

  Future<ScheduleSet?> getScheduleSet(String id) async {
    final s = await getSemester(id);
    if (s == null) return null;
    return ScheduleSet(
      id: s.id,
      name: s.name,
      semesterStart: s.semesterStart,
      sortOrder: s.sortOrder,
    );
  }

  Future<void> insertScheduleSet(ScheduleSet set) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final sync = SyncMetadata.now(ownerId: ownerId);
    final semester = Semester(
      id: set.id,
      name: set.name,
      semesterStart: set.semesterStart,
      sortOrder: set.sortOrder,
      sync: sync,
    );
    await db.transaction((txn) async {
      await txn.insert(
        'semesters',
        semester.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      final existingSlots = await txn.query(
        'semester_time_slots',
        where: 'semester_id = ? AND deleted_at IS NULL',
        whereArgs: [semester.id],
        limit: 1,
      );
      if (existingSlots.isEmpty) {
        for (final slot in defaultTimeSlots) {
          await txn.insert(
            'semester_time_slots',
            SemesterTimeSlot(
              id: const Uuid().v4(),
              semesterId: semester.id,
              period: slot.period,
              startTime: slot.startTime,
              endTime: slot.endTime,
              sync: sync,
            ).toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }
    });
  }

  Future<void> updateScheduleSet(ScheduleSet set) async {
    final existing = await getSemester(set.id);
    final updated = (existing ??
            Semester(
              id: set.id,
              name: set.name,
              semesterStart: set.semesterStart,
              sortOrder: set.sortOrder,
            ))
        .copyWith(
          name: set.name,
          semesterStart: set.semesterStart,
          sortOrder: set.sortOrder,
        );
    await upsertSemester(updated);
  }

  Future<void> deleteScheduleSet(String id) => softDeleteSemester(id);

  Future<List<Course>> getCoursesBySet(String setId) async {
    final db = await database;
    final rows = await db.rawQuery(
      '''
      SELECT
        sl.id AS id,
        su.id AS subject_id,
        su.name AS name,
        sl.room AS room,
        su.teacher AS teacher,
        sl.day AS day,
        sl.start_period AS startPeriod,
        sl.duration AS duration,
        sl.active_weeks AS activeWeeks,
        su.color_value AS colorValue,
        su.note AS note,
        su.semester_id AS scheduleSetId,
        sl.reminder_minutes_before AS reminderMinutesBefore
      FROM schedule_slots sl
      INNER JOIN subjects su ON su.id = sl.subject_id
      WHERE su.semester_id = ?
        AND su.deleted_at IS NULL
        AND sl.deleted_at IS NULL
      ORDER BY sl.day ASC, sl.start_period ASC
      ''',
      [setId],
    );
    return rows.map(Course.fromMap).toList();
  }

  Future<List<Course>> getCourses() async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT
        sl.id AS id,
        su.id AS subject_id,
        su.name AS name,
        sl.room AS room,
        su.teacher AS teacher,
        sl.day AS day,
        sl.start_period AS startPeriod,
        sl.duration AS duration,
        sl.active_weeks AS activeWeeks,
        su.color_value AS colorValue,
        su.note AS note,
        su.semester_id AS scheduleSetId,
        sl.reminder_minutes_before AS reminderMinutesBefore
      FROM schedule_slots sl
      INNER JOIN subjects su ON su.id = sl.subject_id
      WHERE su.deleted_at IS NULL
        AND sl.deleted_at IS NULL
      ORDER BY sl.day ASC, sl.start_period ASC
    ''');
    return rows.map(Course.fromMap).toList();
  }

  Future<Course?> getCourse(String id) async {
    final db = await database;
    final rows = await db.rawQuery(
      '''
      SELECT
        sl.id AS id,
        su.id AS subject_id,
        su.name AS name,
        sl.room AS room,
        su.teacher AS teacher,
        sl.day AS day,
        sl.start_period AS startPeriod,
        sl.duration AS duration,
        sl.active_weeks AS activeWeeks,
        su.color_value AS colorValue,
        su.note AS note,
        su.semester_id AS scheduleSetId,
        sl.reminder_minutes_before AS reminderMinutesBefore
      FROM schedule_slots sl
      INNER JOIN subjects su ON su.id = sl.subject_id
      WHERE sl.id = ? AND su.deleted_at IS NULL AND sl.deleted_at IS NULL
      LIMIT 1
      ''',
      [id],
    );
    return rows.isEmpty ? null : Course.fromMap(rows.first);
  }

  Future<void> insertCourse(Course course) async {
    await insertCourses([course]);
  }

  Future<void> insertCourses(List<Course> courses) async {
    if (courses.isEmpty) return;
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final now = DateTime.now().toUtc();
    final sync = SyncMetadata.now(ownerId: ownerId, clock: now);

    await db.transaction((txn) async {
      for (final course in courses) {
        final semId = course.scheduleSetId.isEmpty
            ? defaultSetId
            : course.scheduleSetId;
        final subjectId = await _findOrCreateSubjectInTxn(
          txn,
          semesterId: semId,
          course: course,
          sync: sync,
        );
        final slot = ScheduleSlot(
          id: course.id.isEmpty ? const Uuid().v4() : course.id,
          subjectId: subjectId,
          day: course.day,
          startPeriod: course.startPeriod,
          duration: course.duration,
          room: course.room,
          activeWeeks: course.activeWeeks,
          reminderMinutesBefore: course.reminderMinutesBefore,
          sync: sync,
        );
        await txn.insert(
          'schedule_slots',
          slot.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });
  }

  Future<void> updateCourse(Course course) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final now = DateTime.now().toUtc();
    final sync = SyncMetadata.now(ownerId: ownerId, clock: now);

    await db.transaction((txn) async {
      final existingSlotRows = await txn.query(
        'schedule_slots',
        where: 'id = ?',
        whereArgs: [course.id],
        limit: 1,
      );
      if (existingSlotRows.isEmpty) {
        final semId = course.scheduleSetId.isEmpty
            ? defaultSetId
            : course.scheduleSetId;
        final subjectId = await _findOrCreateSubjectInTxn(
          txn,
          semesterId: semId,
          course: course,
          sync: sync,
        );
        await txn.insert(
          'schedule_slots',
          ScheduleSlot(
            id: course.id,
            subjectId: subjectId,
            day: course.day,
            startPeriod: course.startPeriod,
            duration: course.duration,
            room: course.room,
            activeWeeks: course.activeWeeks,
            reminderMinutesBefore: course.reminderMinutesBefore,
            sync: sync,
          ).toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        return;
      }

      final existingSlot = ScheduleSlot.fromMap(existingSlotRows.first);
      final existingSubjectRows = await txn.query(
        'subjects',
        where: 'id = ?',
        whereArgs: [existingSlot.subjectId],
        limit: 1,
      );

      var targetSubjectId = existingSlot.subjectId;
      if (existingSubjectRows.isNotEmpty) {
        final currentSubject = Subject.fromMap(existingSubjectRows.first);
        final newName = course.name.trim();
        if (currentSubject.name == newName) {
          // 同名更新：同步刷新课程元信息
          await txn.update(
            'subjects',
            currentSubject
                .copyWith(
                  teacher: course.teacher.trim(),
                  colorValue: course.colorValue,
                  note: course.note.trim(),
                  sync: currentSubject.sync.markDirty(
                    ownerId: ownerId,
                    clock: now,
                  ),
                )
                .toMap(),
            where: 'id = ?',
            whereArgs: [currentSubject.id],
          );
        } else {
          // 改名时：如果该课程下只有这一条排课，直接改名；否则绑定/创建新 Subject，不破坏其他排课
          final siblingCount = Sqflite.firstIntValue(
            await txn.rawQuery(
              'SELECT COUNT(*) FROM schedule_slots '
              'WHERE subject_id = ? AND deleted_at IS NULL',
              [currentSubject.id],
            ),
          );
          if ((siblingCount ?? 0) <= 1) {
            await txn.update(
              'subjects',
              currentSubject
                  .copyWith(
                    name: newName,
                    teacher: course.teacher.trim(),
                    colorValue: course.colorValue,
                    note: course.note.trim(),
                    sync: currentSubject.sync.markDirty(
                      ownerId: ownerId,
                      clock: now,
                    ),
                  )
                  .toMap(),
              where: 'id = ?',
              whereArgs: [currentSubject.id],
            );
          } else {
            targetSubjectId = await _findOrCreateSubjectInTxn(
              txn,
              semesterId: currentSubject.semesterId,
              course: course,
              sync: sync,
            );
          }
        }
      }

      await txn.update(
        'schedule_slots',
        existingSlot
            .copyWith(
              subjectId: targetSubjectId,
              day: course.day,
              startPeriod: course.startPeriod,
              duration: course.duration,
              room: course.room,
              activeWeeks: course.activeWeeks,
              reminderMinutesBefore: course.reminderMinutesBefore,
              sync: existingSlot.sync.markDirty(ownerId: ownerId, clock: now),
            )
            .toMap(),
        where: 'id = ?',
        whereArgs: [course.id],
      );
    });
  }

  Future<void> deleteCourse(String id) async {
    final db = await database;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await db.transaction((txn) async {
      final rows = await txn.query(
        'schedule_slots',
        columns: ['subject_id'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      await txn.update(
        'schedule_slots',
        {
          'deleted_at': nowIso,
          'updated_at': nowIso,
          'sync_status': SyncStatus.dirty.code,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      if (rows.isEmpty) return;
      final subjectId = rows.first['subject_id'] as String;
      await _cleanupEmptySubjectInTxn(txn, subjectId, nowIso);
    });
  }

  Future<void> deleteCoursesBySet(String setId) async {
    final db = await database;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await db.transaction((txn) async {
      final subjects = await txn.query(
        'subjects',
        columns: ['id'],
        where: 'semester_id = ? AND deleted_at IS NULL',
        whereArgs: [setId],
      );
      for (final row in subjects) {
        final subjectId = row['id'] as String;
        await txn.update(
          'schedule_slots',
          {
            'deleted_at': nowIso,
            'updated_at': nowIso,
            'sync_status': SyncStatus.dirty.code,
          },
          where: 'subject_id = ? AND deleted_at IS NULL',
          whereArgs: [subjectId],
        );
        await _cleanupEmptySubjectInTxn(txn, subjectId, nowIso);
      }
    });
  }

  /// 仅当课程下已无排课、且没有任何笔记/题库/DDL 时才软删除 Subject，防止误删学习资料。
  Future<void> _cleanupEmptySubjectInTxn(
    Transaction txn,
    String subjectId,
    String nowIso,
  ) async {
    final slotCount = Sqflite.firstIntValue(
      await txn.rawQuery(
        'SELECT COUNT(*) FROM schedule_slots WHERE subject_id = ? AND deleted_at IS NULL',
        [subjectId],
      ),
    );
    if ((slotCount ?? 0) > 0) return;

    final noteCount = Sqflite.firstIntValue(
      await txn.rawQuery(
        'SELECT COUNT(*) FROM course_notes WHERE subject_id = ? AND deleted_at IS NULL',
        [subjectId],
      ),
    );
    final quizCount = Sqflite.firstIntValue(
      await txn.rawQuery(
        'SELECT COUNT(*) FROM quiz_questions WHERE subject_id = ? AND deleted_at IS NULL',
        [subjectId],
      ),
    );
    final taskCount = Sqflite.firstIntValue(
      await txn.rawQuery(
        'SELECT COUNT(*) FROM task_events WHERE subject_id = ? AND deleted_at IS NULL',
        [subjectId],
      ),
    );
    if ((noteCount ?? 0) == 0 &&
        (quizCount ?? 0) == 0 &&
        (taskCount ?? 0) == 0) {
      await txn.update(
        'subjects',
        {
          'deleted_at': nowIso,
          'updated_at': nowIso,
          'sync_status': SyncStatus.dirty.code,
        },
        where: 'id = ?',
        whereArgs: [subjectId],
      );
    }
  }

  Future<String> _findOrCreateSubjectInTxn(
    Transaction txn, {
    required String semesterId,
    required Course course,
    required SyncMetadata sync,
  }) async {
    final name = course.name.trim().isEmpty ? '未命名课程' : course.name.trim();
    if (course.subjectId != null && course.subjectId!.isNotEmpty) {
      final byId = await txn.query(
        'subjects',
        columns: ['id'],
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [course.subjectId],
        limit: 1,
      );
      if (byId.isNotEmpty) return course.subjectId!;
    }

    final existing = await txn.query(
      'subjects',
      columns: ['id'],
      where: 'semester_id = ? AND name = ? AND deleted_at IS NULL',
      whereArgs: [semesterId, name],
      limit: 1,
    );
    if (existing.isNotEmpty) return existing.first['id'] as String;

    final subject = Subject(
      id: const Uuid().v4(),
      semesterId: semesterId,
      name: name,
      teacher: course.teacher.trim(),
      colorValue: course.colorValue,
      note: course.note.trim(),
      sync: sync,
    );
    await txn.insert(
      'subjects',
      subject.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    return subject.id;
  }

  // ============ 时间表 CRUD ============

  Future<List<TimeSlot>> getTimeSlots({String? semesterId}) async {
    final db = await database;
    final targetSemId = semesterId ?? await _resolveDefaultSemesterId(db);
    if (targetSemId == null) return List.from(defaultTimeSlots);

    final rows = await db.query(
      'semester_time_slots',
      where: 'semester_id = ? AND deleted_at IS NULL',
      whereArgs: [targetSemId],
      orderBy: 'period ASC',
    );
    if (rows.isEmpty) return List.from(defaultTimeSlots);
    return rows
        .map(
          (r) => TimeSlot(
            period: r['period'] as int,
            startTime: r['start_time'] as String,
            endTime: r['end_time'] as String,
          ),
        )
        .toList();
  }

  Future<void> updateTimeSlot(TimeSlot slot, {String? semesterId}) async {
    final db = await database;
    final targetSemId = semesterId ?? await _resolveDefaultSemesterId(db);
    if (targetSemId == null) return;
    final ownerId = await getCurrentOwnerId();
    final now = DateTime.now().toUtc();

    final existing = await db.query(
      'semester_time_slots',
      where: 'semester_id = ? AND period = ? AND deleted_at IS NULL',
      whereArgs: [targetSemId, slot.period],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      await db.update(
        'semester_time_slots',
        {
          'start_time': slot.startTime,
          'end_time': slot.endTime,
          'owner_id': existing.first['owner_id'] ?? ownerId,
          'updated_at': now.toIso8601String(),
          'sync_status': SyncStatus.dirty.code,
        },
        where: 'id = ?',
        whereArgs: [existing.first['id']],
      );
    } else {
      await db.insert(
        'semester_time_slots',
        SemesterTimeSlot(
          id: const Uuid().v4(),
          semesterId: targetSemId,
          period: slot.period,
          startTime: slot.startTime,
          endTime: slot.endTime,
          sync: SyncMetadata.now(ownerId: ownerId, clock: now),
        ).toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<void> saveTimeSlots(List<TimeSlot> slots, {String? semesterId}) async {
    final db = await database;
    final targetSemId = semesterId ?? await _resolveDefaultSemesterId(db);
    if (targetSemId == null) return;
    final ownerId = await getCurrentOwnerId();
    final now = DateTime.now().toUtc();
    final nowIso = now.toIso8601String();
    final sync = SyncMetadata.now(ownerId: ownerId, clock: now);

    await db.transaction((txn) async {
      await txn.update(
        'semester_time_slots',
        {
          'deleted_at': nowIso,
          'updated_at': nowIso,
          'sync_status': SyncStatus.dirty.code,
        },
        where: 'semester_id = ? AND deleted_at IS NULL',
        whereArgs: [targetSemId],
      );
      for (final slot in slots) {
        await txn.insert(
          'semester_time_slots',
          SemesterTimeSlot(
            id: const Uuid().v4(),
            semesterId: targetSemId,
            period: slot.period,
            startTime: slot.startTime,
            endTime: slot.endTime,
            sync: sync,
          ).toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });
  }

  Future<String?> _resolveDefaultSemesterId(Database db) async {
    final rows = await db.query(
      'semesters',
      columns: ['id'],
      where: 'deleted_at IS NULL',
      orderBy: 'sort_order ASC, created_at ASC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['id'] as String;
  }

  // ============ JSON 导出 / 导入（兼容 v1.0 / v2.0） ============

  Future<String> exportToJson({String? activeSemesterId}) async {
    final courses = await getCourses();
    final timeSlots = await getTimeSlots(semesterId: activeSemesterId);
    final scheduleSets = await getScheduleSets();
    final data = {
      'version': '2.0',
      'exportDate': DateTime.now().toIso8601String(),
      'scheduleSets': scheduleSets.map((s) => s.toMap()).toList(),
      'courses': courses.map((c) => c.toMap()).toList(),
      'timeSlots': timeSlots.map((t) => t.toMap()).toList(),
    };
    return const JsonEncoder.withIndent('  ').convert(data);
  }

  Future<Map<String, dynamic>> importFromJson(String jsonStr) async {
    try {
      final imported = ScheduleDataValidator.parseBackupJson(jsonStr);
      if (imported.timeSlots.isEmpty) {
        final existingSlots = await getTimeSlots();
        ScheduleDataValidator.ensureCoursesFitTimeSlots(
          imported.courses,
          existingSlots,
        );
      }

      final db = await database;
      final ownerId = await getCurrentOwnerId();
      final now = DateTime.now().toUtc();
      final nowIso = now.toIso8601String();
      final sync = SyncMetadata.now(ownerId: ownerId, clock: now);
      final slotsToWrite = imported.timeSlots.isNotEmpty
          ? imported.timeSlots
          : await getTimeSlots();

      await db.transaction((txn) async {
        // 软删除现有学期与课表，保持云端同步墓碑一致
        final existingSemesters = await txn.query(
          'semesters',
          columns: ['id'],
          where: 'deleted_at IS NULL',
        );
        for (final row in existingSemesters) {
          await _softDeleteSemesterInTxn(txn, row['id'] as String, nowIso);
        }

        final targetSemesters = imported.isLegacy
            ? [
                Semester(
                  id: defaultSetId,
                  name: '我的课表',
                  semesterStart: defaultSemesterStart,
                  sync: sync,
                ),
              ]
            : imported.scheduleSets
                  .map(
                    (s) => Semester(
                      id: s.id,
                      name: s.name,
                      semesterStart: s.semesterStart,
                      sortOrder: s.sortOrder,
                      sync: sync,
                    ),
                  )
                  .toList();

        for (final sem in targetSemesters) {
          await txn.insert(
            'semesters',
            sem.toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          for (final slot in slotsToWrite) {
            await txn.insert(
              'semester_time_slots',
              SemesterTimeSlot(
                id: const Uuid().v4(),
                semesterId: sem.id,
                period: slot.period,
                startTime: slot.startTime,
                endTime: slot.endTime,
                sync: sync,
              ).toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }

        final fallbackSemesterId = targetSemesters.first.id;
        for (final course in imported.courses) {
          final semId = course.scheduleSetId.isEmpty
              ? fallbackSemesterId
              : course.scheduleSetId;
          final subjectId = await _findOrCreateSubjectInTxn(
            txn,
            semesterId: semId,
            course: course,
            sync: sync,
          );
          await txn.insert(
            'schedule_slots',
            ScheduleSlot(
              id: course.id,
              subjectId: subjectId,
              day: course.day,
              startPeriod: course.startPeriod,
              duration: course.duration,
              room: course.room,
              activeWeeks: course.activeWeeks,
              reminderMinutesBefore: course.reminderMinutesBefore,
              sync: sync,
            ).toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      });

      return {
        'version': imported.version,
        'coursesCount': imported.courses.length,
        'timeSlotsCount': imported.timeSlots.length,
        'setsCount': imported.isLegacy ? 1 : imported.scheduleSets.length,
      };
    } on ScheduleDataValidationException catch (e) {
      throw Exception('备份校验失败：${e.message}');
    } on FormatException catch (e) {
      throw Exception('JSON 格式错误: $e');
    } on DatabaseException catch (e) {
      throw Exception('数据库导入失败: $e');
    } catch (e) {
      throw Exception('导入失败: $e');
    }
  }
}

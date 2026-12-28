import 'dart:convert';

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../models/course.dart';
import '../models/time_slot.dart';
import '../models/workspace/workspace_models.dart';
import '../utils/constants.dart';

/// SQLite Schema v8 — 面向「以课程为中心 + 云端账号双向同步 + 本地 AI Append-Only 对话账本」的个人学习工作台。
///
/// 所有同步业务表均包含统一的同步元字段：
/// `owner_id`, `created_at`, `updated_at`, `server_updated_at`, `deleted_at`, `sync_status`
/// AI 对话表（`ai_chat_conversations` / `ai_chat_messages` / `ai_chat_compactions`）仅保存在本机，不参与云同步，
/// 并通过 `ai_chat_conversations.owner_id` 实现同设备多账号隔离。
class WorkspaceDatabaseSchema {
  static const int version = 8;

  /// 按外键依赖从父表到子表的拓扑序排列；云同步 push/pull 严格遵守此顺序。
  static const List<String> syncableTables = [
    'semesters',
    'semester_time_slots',
    'subjects',
    'schedule_slots',
    'task_events',
    'course_notes',
    'quiz_questions',
    'quiz_attempts',
  ];

  /// 各表允许写入的合法列白名单（供安全原位 Upsert 与云端下发字段过滤使用）。
  static const Map<String, Set<String>> allowedColumnsByTable = {
    'sync_meta': {'key', 'value'},
    'semesters': {
      'id',
      'name',
      'semester_start',
      'max_weeks',
      'sort_order',
      'owner_id',
      'created_at',
      'updated_at',
      'server_updated_at',
      'deleted_at',
      'sync_status',
    },
    'semester_time_slots': {
      'id',
      'semester_id',
      'period',
      'start_time',
      'end_time',
      'owner_id',
      'created_at',
      'updated_at',
      'server_updated_at',
      'deleted_at',
      'sync_status',
    },
    'subjects': {
      'id',
      'semester_id',
      'name',
      'teacher',
      'color_value',
      'note',
      'owner_id',
      'created_at',
      'updated_at',
      'server_updated_at',
      'deleted_at',
      'sync_status',
    },
    'schedule_slots': {
      'id',
      'subject_id',
      'day',
      'start_period',
      'duration',
      'room',
      'active_weeks',
      'reminder_minutes_before',
      'owner_id',
      'created_at',
      'updated_at',
      'server_updated_at',
      'deleted_at',
      'sync_status',
    },
    'task_events': {
      'id',
      'semester_id',
      'subject_id',
      'kind',
      'title',
      'due_at',
      'location',
      'note',
      'is_done',
      'reminder_minutes_before',
      'owner_id',
      'created_at',
      'updated_at',
      'server_updated_at',
      'deleted_at',
      'sync_status',
    },
    'course_notes': {
      'id',
      'subject_id',
      'title',
      'markdown',
      'is_pinned',
      'owner_id',
      'created_at',
      'updated_at',
      'server_updated_at',
      'deleted_at',
      'sync_status',
    },
    'quiz_questions': {
      'id',
      'subject_id',
      'chapter',
      'kind',
      'stem',
      'options',
      'answer',
      'explanation',
      'owner_id',
      'created_at',
      'updated_at',
      'server_updated_at',
      'deleted_at',
      'sync_status',
    },
    'quiz_attempts': {
      'id',
      'question_id',
      'is_wrong',
      'wrong_count',
      'correct_count',
      'last_reviewed_at',
      'owner_id',
      'created_at',
      'updated_at',
      'server_updated_at',
      'deleted_at',
      'sync_status',
    },
    'ai_chat_conversations': {
      'id',
      'owner_id',
      'title',
      'semester_id',
      'is_pinned',
      'last_message_preview',
      'message_count',
      'last_prompt_tokens',
      'last_total_tokens',
      'last_usage_seq',
      'context_window_limit',
      'latest_compaction_seq',
      'created_at',
      'updated_at',
    },
    'ai_chat_messages': {
      'id',
      'conversation_id',
      'role',
      'mode',
      'content',
      'reasoning_content',
      'attachments_json',
      'plan_json',
      'commit_status',
      'workflow_kind',
      'error_message',
      'error_detail',
      'seq',
      'entry_type',
      'tool_call_id',
      'tool_name',
      'tool_calls_json',
      'prompt_tokens',
      'completion_tokens',
      'total_tokens',
      'cache_hit_tokens',
      'estimated_tokens',
      'is_archived',
      'created_at',
      'updated_at',
    },
    'ai_chat_compactions': {
      'id',
      'conversation_id',
      'summary',
      'compacted_through_seq',
      'source_message_count',
      'summary_tokens',
      'created_at',
    },
  };

  /// 安全原位 Upsert（严禁使用 SQLite `INSERT OR REPLACE` / `ConflictAlgorithm.replace`）：
  ///
  /// 在 `PRAGMA foreign_keys = ON` + `ON DELETE CASCADE` / `ON DELETE SET NULL`
  /// 约束下，`INSERT OR REPLACE` 会先物理删除父表行从而静默级联清空所有子表记录。
  /// 本方法改为「事务内原位 `UPDATE` → 0 行受影响时 `INSERT (abort)`」，
  /// 既彻底规避级联误删，又兼容全版本 SQLite（含低版本 Android SQLite < 3.24）。
  static Future<void> upsertRowSafe(
    DatabaseExecutor executor,
    String table,
    Map<String, dynamic> row, {
    String conflictColumn = 'id',
  }) async {
    final allowed = allowedColumnsByTable[table];
    if (allowed == null) {
      throw ArgumentError.value(table, 'table', '不支持的表名');
    }
    if (!allowed.contains(conflictColumn)) {
      throw ArgumentError.value(conflictColumn, 'conflictColumn', '无效的主键列');
    }

    final filtered = <String, dynamic>{};
    for (final entry in row.entries) {
      if (allowed.contains(entry.key)) {
        filtered[entry.key] = entry.value;
      }
    }

    final conflictValue = filtered[conflictColumn];
    if (conflictValue == null) {
      throw ArgumentError('写入 $table 缺少主键列 $conflictColumn');
    }

    Future<void> run(DatabaseExecutor exec) async {
      final updateValues = Map<String, dynamic>.from(filtered)
        ..remove(conflictColumn);
      if (updateValues.isEmpty) {
        await exec.insert(
          table,
          filtered,
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        return;
      }
      final updated = await exec.update(
        table,
        updateValues,
        where: '$conflictColumn = ?',
        whereArgs: [conflictValue],
      );
      if (updated == 0) {
        await exec.insert(
          table,
          filtered,
          conflictAlgorithm: ConflictAlgorithm.abort,
        );
      }
    }

    if (executor is Database) {
      await executor.transaction((txn) => run(txn));
    } else {
      await run(executor);
    }
  }

  static const String _syncColumns = '''
    owner_id TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    server_updated_at TEXT,
    deleted_at TEXT,
    sync_status INTEGER NOT NULL DEFAULT 1
  ''';

  static Future<void> createV5Tables(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS semesters (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        semester_start TEXT NOT NULL,
        max_weeks INTEGER NOT NULL DEFAULT 25,
        sort_order INTEGER NOT NULL DEFAULT 0,
        $_syncColumns
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS semester_time_slots (
        id TEXT PRIMARY KEY,
        semester_id TEXT NOT NULL,
        period INTEGER NOT NULL,
        start_time TEXT NOT NULL,
        end_time TEXT NOT NULL,
        $_syncColumns,
        FOREIGN KEY (semester_id) REFERENCES semesters(id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS subjects (
        id TEXT PRIMARY KEY,
        semester_id TEXT NOT NULL,
        name TEXT NOT NULL,
        teacher TEXT NOT NULL DEFAULT '',
        color_value INTEGER NOT NULL DEFAULT 4283215696,
        note TEXT NOT NULL DEFAULT '',
        $_syncColumns,
        FOREIGN KEY (semester_id) REFERENCES semesters(id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS schedule_slots (
        id TEXT PRIMARY KEY,
        subject_id TEXT NOT NULL,
        day INTEGER NOT NULL,
        start_period INTEGER NOT NULL,
        duration INTEGER NOT NULL DEFAULT 2,
        room TEXT NOT NULL DEFAULT '',
        active_weeks TEXT NOT NULL DEFAULT '[]',
        reminder_minutes_before INTEGER NOT NULL DEFAULT 15,
        $_syncColumns,
        FOREIGN KEY (subject_id) REFERENCES subjects(id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS task_events (
        id TEXT PRIMARY KEY,
        semester_id TEXT NOT NULL,
        subject_id TEXT,
        kind TEXT NOT NULL DEFAULT 'ddl',
        title TEXT NOT NULL,
        due_at TEXT NOT NULL,
        location TEXT NOT NULL DEFAULT '',
        note TEXT NOT NULL DEFAULT '',
        is_done INTEGER NOT NULL DEFAULT 0,
        reminder_minutes_before INTEGER NOT NULL DEFAULT 60,
        $_syncColumns,
        FOREIGN KEY (semester_id) REFERENCES semesters(id) ON DELETE CASCADE,
        FOREIGN KEY (subject_id) REFERENCES subjects(id) ON DELETE SET NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS course_notes (
        id TEXT PRIMARY KEY,
        subject_id TEXT NOT NULL,
        title TEXT NOT NULL,
        markdown TEXT NOT NULL DEFAULT '',
        is_pinned INTEGER NOT NULL DEFAULT 0,
        $_syncColumns,
        FOREIGN KEY (subject_id) REFERENCES subjects(id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS quiz_questions (
        id TEXT PRIMARY KEY,
        subject_id TEXT NOT NULL,
        chapter TEXT NOT NULL DEFAULT '未分章',
        kind TEXT NOT NULL DEFAULT 'single',
        stem TEXT NOT NULL,
        options TEXT NOT NULL DEFAULT '{}',
        answer TEXT NOT NULL,
        explanation TEXT NOT NULL DEFAULT '',
        $_syncColumns,
        FOREIGN KEY (subject_id) REFERENCES subjects(id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS quiz_attempts (
        id TEXT PRIMARY KEY,
        question_id TEXT NOT NULL,
        is_wrong INTEGER NOT NULL DEFAULT 0,
        wrong_count INTEGER NOT NULL DEFAULT 0,
        correct_count INTEGER NOT NULL DEFAULT 0,
        last_reviewed_at TEXT NOT NULL,
        $_syncColumns,
        FOREIGN KEY (question_id) REFERENCES quiz_questions(id) ON DELETE CASCADE
      )
    ''');

    // 常用查询与同步索引
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_time_slots_semester '
      'ON semester_time_slots (semester_id, period)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_subjects_semester '
      'ON subjects (semester_id, deleted_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_slots_subject '
      'ON schedule_slots (subject_id, deleted_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_tasks_semester_due '
      'ON task_events (semester_id, due_at, deleted_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_notes_subject '
      'ON course_notes (subject_id, is_pinned, updated_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_quiz_subject_chapter '
      'ON quiz_questions (subject_id, chapter, deleted_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_attempts_question '
      'ON quiz_attempts (question_id, is_wrong)',
    );

    await ensurePerformanceIndexes(db);
    await ensureUniqueConstraints(db);
  }

  /// 幂等补齐热查询与同步脏标覆盖索引（兼容存量 v7 数据库，不改动表结构或版本号）。
  static Future<void> ensurePerformanceIndexes(DatabaseExecutor db) async {
    // task_events 按课程聚合未完成计数（getSubjectStatsBySemester / deleteSubject / rollback）
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_tasks_subject_active '
      'ON task_events (subject_id, deleted_at, is_done)',
    );
    // task_events 按学期 + 课程筛选（getTaskEvents）
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_tasks_semester_subject '
      'ON task_events (semester_id, subject_id, deleted_at)',
    );
    // course_notes 按课程聚合计数与排序（覆盖 deleted_at 过滤）
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_notes_subject_active '
      'ON course_notes (subject_id, deleted_at, is_pinned, updated_at)',
    );
    // 8 张云同步业务表的脏记录计数与拉取索引（覆盖 sync_status 与 owner_id）
    for (final table in syncableTables) {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_${table}_sync_status '
        'ON $table (sync_status, owner_id)',
      );
    }
  }

  static final Expando<bool> _aiChatTablesEnsured = Expando<bool>(
    'ai_chat_tables_ensured',
  );

  /// 创建 SQLite v7 本地 AI 对话 Append-Only 账本与压缩摘要持久化表（仅存本机，不进 `syncableTables`）。
  static Future<void> createAiChatTablesV7(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS ai_chat_conversations (
        id TEXT PRIMARY KEY,
        owner_id TEXT,
        title TEXT NOT NULL,
        semester_id TEXT,
        is_pinned INTEGER NOT NULL DEFAULT 0,
        last_message_preview TEXT NOT NULL DEFAULT '',
        message_count INTEGER NOT NULL DEFAULT 0,
        last_prompt_tokens INTEGER NOT NULL DEFAULT 0,
        last_total_tokens INTEGER NOT NULL DEFAULT 0,
        last_usage_seq INTEGER NOT NULL DEFAULT 0,
        context_window_limit INTEGER NOT NULL DEFAULT 64000,
        latest_compaction_seq INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS ai_chat_messages (
        id TEXT PRIMARY KEY,
        conversation_id TEXT NOT NULL,
        role TEXT NOT NULL,
        mode TEXT NOT NULL DEFAULT 'chat',
        content TEXT NOT NULL DEFAULT '',
        reasoning_content TEXT NOT NULL DEFAULT '',
        attachments_json TEXT NOT NULL DEFAULT '[]',
        plan_json TEXT,
        commit_status TEXT NOT NULL DEFAULT 'none',
        workflow_kind TEXT,
        error_message TEXT,
        error_detail TEXT,
        seq INTEGER NOT NULL DEFAULT 0,
        entry_type TEXT NOT NULL DEFAULT 'message',
        tool_call_id TEXT,
        tool_name TEXT,
        tool_calls_json TEXT,
        prompt_tokens INTEGER,
        completion_tokens INTEGER,
        total_tokens INTEGER,
        cache_hit_tokens INTEGER,
        estimated_tokens INTEGER NOT NULL DEFAULT 0,
        is_archived INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        FOREIGN KEY (conversation_id) REFERENCES ai_chat_conversations(id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS ai_chat_compactions (
        id TEXT PRIMARY KEY,
        conversation_id TEXT NOT NULL,
        summary TEXT NOT NULL,
        compacted_through_seq INTEGER NOT NULL,
        source_message_count INTEGER NOT NULL DEFAULT 0,
        summary_tokens INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        FOREIGN KEY (conversation_id) REFERENCES ai_chat_conversations(id) ON DELETE CASCADE
      )
    ''');

    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_ai_conv_pinned_updated '
      'ON ai_chat_conversations (is_pinned DESC, updated_at DESC)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_ai_msg_conv_created '
      'ON ai_chat_messages (conversation_id, created_at ASC)',
    );
  }

  /// 兼容旧名：委托到 [upgradeAiChatTablesToV7] 完成表创建与 v7 幂等列补齐。
  static Future<void> createAiChatTablesV6(DatabaseExecutor db) =>
      upgradeAiChatTablesToV7(db);

  static Future<void> _addColumnIfMissing(
    DatabaseExecutor db,
    String table,
    String column,
    String definition,
  ) async {
    final cols = await db.rawQuery('PRAGMA table_info($table)');
    if (cols.any((c) => c['name'] == column)) return;
    await db.execute('ALTER TABLE $table ADD COLUMN $column $definition');
  }

  /// 幂等执行 v6 -> v7 AI 账本表结构升级与存量 `seq` 回填。
  static Future<void> upgradeAiChatTablesToV7(DatabaseExecutor db) async {
    await createAiChatTablesV7(db);

    await _addColumnIfMissing(
      db,
      'ai_chat_conversations',
      'last_prompt_tokens',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_conversations',
      'last_total_tokens',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_conversations',
      'last_usage_seq',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_conversations',
      'context_window_limit',
      'INTEGER NOT NULL DEFAULT 64000',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_conversations',
      'latest_compaction_seq',
      'INTEGER NOT NULL DEFAULT 0',
    );

    await _addColumnIfMissing(
      db,
      'ai_chat_messages',
      'seq',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_messages',
      'entry_type',
      "TEXT NOT NULL DEFAULT 'message'",
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_messages',
      'tool_call_id',
      'TEXT',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_messages',
      'tool_name',
      'TEXT',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_messages',
      'tool_calls_json',
      'TEXT',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_messages',
      'prompt_tokens',
      'INTEGER',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_messages',
      'completion_tokens',
      'INTEGER',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_messages',
      'total_tokens',
      'INTEGER',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_messages',
      'cache_hit_tokens',
      'INTEGER',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_messages',
      'estimated_tokens',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await _addColumnIfMissing(
      db,
      'ai_chat_messages',
      'is_archived',
      'INTEGER NOT NULL DEFAULT 0',
    );

    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_ai_msg_conv_seq '
      'ON ai_chat_messages (conversation_id, seq ASC, created_at ASC)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_ai_compact_conv_seq '
      'ON ai_chat_compactions (conversation_id, compacted_through_seq DESC)',
    );

    // 按 conversation_id 分组，依据 created_at ASC, rowid ASC 回填 seq = 1, 2, ...
    final zeroSeqRows = await db.rawQuery(
      'SELECT id, conversation_id FROM ai_chat_messages '
      'WHERE seq IS NULL OR seq <= 0 '
      'ORDER BY conversation_id ASC, created_at ASC, rowid ASC',
    );
    if (zeroSeqRows.isNotEmpty) {
      final maxSeqByConv = <String, int>{};
      for (final row in zeroSeqRows) {
        final convId = (row['conversation_id'] ?? '').toString();
        final msgId = (row['id'] ?? '').toString();
        if (convId.isEmpty || msgId.isEmpty) continue;
        var currentMax = maxSeqByConv[convId];
        if (currentMax == null) {
          final maxRows = await db.rawQuery(
            'SELECT COALESCE(MAX(seq), 0) AS max_seq FROM ai_chat_messages '
            'WHERE conversation_id = ?',
            [convId],
          );
          currentMax = (maxRows.first['max_seq'] as num?)?.toInt() ?? 0;
        }
        final nextSeq = currentMax + 1;
        maxSeqByConv[convId] = nextSeq;
        await db.update(
          'ai_chat_messages',
          {'seq': nextSeq},
          where: 'id = ?',
          whereArgs: [msgId],
        );
      }
    }

    if (db is Database) {
      _aiChatTablesEnsured[db] = true;
    }
  }

  static final Expando<bool> _v8ColumnsEnsured = Expando<bool>(
    'v8_columns_ensured',
  );

  /// 幂等执行 v7 -> v8 升级：
  /// 1) 为 8 张同步表补齐 `server_updated_at TEXT`，并将已同步行（`sync_status = 0`）回填为 `updated_at`（BE-03）；
  /// 2) 为 `ai_chat_conversations` 补齐 `owner_id TEXT` 及索引，实现同设备多账号会话隔离（DATA-02/DATA-18）。
  static Future<void> upgradeToV8(DatabaseExecutor db) async {
    for (final table in syncableTables) {
      if (!await _tableExists(db, table)) continue;
      await _addColumnIfMissing(db, table, 'server_updated_at', 'TEXT');
      await db.execute(
        'UPDATE $table SET server_updated_at = updated_at '
        'WHERE sync_status = 0 AND server_updated_at IS NULL',
      );
    }
    await upgradeAiChatTablesToV7(db);
    await _addColumnIfMissing(
      db,
      'ai_chat_conversations',
      'owner_id',
      'TEXT',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_ai_conv_owner_pinned_updated '
      'ON ai_chat_conversations (owner_id, is_pinned DESC, updated_at DESC)',
    );
    if (db is Database) {
      _v8ColumnsEnsured[db] = true;
    }
  }

  /// 幂等确保 v8 列存在（兼容单测中直接注入的 v5/v7 内存库）。
  static Future<void> ensureV8Columns(DatabaseExecutor db) async {
    if (db is Database) {
      if (_v8ColumnsEnsured[db] == true) return;
      await upgradeToV8(db);
      return;
    }
    await upgradeToV8(db);
  }

  /// 幂等补齐 AI 对话表（按 `Database` 实例 `Expando<bool>` 缓存，兼容注入的 v5/v6 内存测试库）。
  static Future<void> ensureAiChatTables(DatabaseExecutor db) async {
    if (db is Database) {
      if (_aiChatTablesEnsured[db] == true) return;
      await upgradeAiChatTablesToV7(db);
      await _addColumnIfMissing(
        db,
        'ai_chat_conversations',
        'owner_id',
        'TEXT',
      );
      return;
    }
    await upgradeAiChatTablesToV7(db);
    await _addColumnIfMissing(
      db,
      'ai_chat_conversations',
      'owner_id',
      'TEXT',
    );
  }

  /// 幂等补齐本地部分唯一索引（兼容既有 v5 老库：先将重复活动行转软删除墓碑再建唯一索引，P2-4.4）。
  static Future<void> ensureUniqueConstraints(DatabaseExecutor db) async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    // 1. 清理同一 (semester_id, period) 的重复活动时间段（保留最新 updated_at / id 最大的一条）
    final dupSlots = await db.rawQuery('''
      SELECT a.id FROM semester_time_slots a
      WHERE a.deleted_at IS NULL
        AND EXISTS (
          SELECT 1 FROM semester_time_slots b
          WHERE b.deleted_at IS NULL
            AND b.semester_id = a.semester_id
            AND b.period = a.period
            AND (b.updated_at > a.updated_at OR (b.updated_at = a.updated_at AND b.id > a.id))
        )
    ''');
    for (final row in dupSlots) {
      await db.update(
        'semester_time_slots',
        {'deleted_at': nowIso, 'updated_at': nowIso},
        where: 'id = ?',
        whereArgs: [row['id']],
      );
    }

    // 2. 清理同一 question_id 的重复活动答题记录（保留最新一条）
    final dupAttempts = await db.rawQuery('''
      SELECT a.id FROM quiz_attempts a
      WHERE a.deleted_at IS NULL
        AND EXISTS (
          SELECT 1 FROM quiz_attempts b
          WHERE b.deleted_at IS NULL
            AND b.question_id = a.question_id
            AND (b.updated_at > a.updated_at OR (b.updated_at = a.updated_at AND b.id > a.id))
        )
    ''');
    for (final row in dupAttempts) {
      await db.update(
        'quiz_attempts',
        {'deleted_at': nowIso, 'updated_at': nowIso},
        where: 'id = ?',
        whereArgs: [row['id']],
      );
    }

    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS uq_time_slots_active_period '
      'ON semester_time_slots (semester_id, period) WHERE deleted_at IS NULL',
    );
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS uq_attempts_active_question '
      'ON quiz_attempts (question_id) WHERE deleted_at IS NULL',
    );
  }

  static Future<void> seedDefaultWorkspace(
    DatabaseExecutor db, {
    DateTime? clock,
  }) async {
    final now = (clock ?? DateTime.now()).toUtc();
    // 首次安装默认空白种子标记为 SyncStatus.synced（未修改），防止新设备登录时把空白种子推送覆盖云端真实主学期（DATA-01）
    final sync = SyncMetadata.now(clock: now, syncStatus: SyncStatus.synced);
    final semester = Semester(
      id: defaultSetId,
      name: '我的课表',
      semesterStart: defaultSemesterStart,
      sortOrder: 0,
      sync: sync,
    );
    await upsertRowSafe(db, 'semesters', semester.toMap());
    for (final slot in defaultTimeSlots) {
      final item = SemesterTimeSlot(
        id: 'slot_${defaultSetId}_${slot.period}',
        semesterId: defaultSetId,
        period: slot.period,
        startTime: slot.startTime,
        endTime: slot.endTime,
        sync: sync,
      );
      await upsertRowSafe(db, 'semester_time_slots', item.toMap());
    }
  }

  /// 将旧版 v1-v4 数据库无损迁移至 v5：
  /// - `schedule_sets` -> `semesters`
  /// - `time_slots` -> 每个学期的 `semester_time_slots`
  /// - `courses` -> 按 `(scheduleSetId, name)` 归并为 `subjects` + `schedule_slots`
  static Future<void> migrateFromLegacyV4(
    DatabaseExecutor db, {
    DateTime? clock,
  }) async {
    await createV5Tables(db);

    final now = (clock ?? DateTime.now()).toUtc();
    final sync = SyncMetadata.now(clock: now);
    const uuid = Uuid();

    final hasLegacySets = await _tableExists(db, 'schedule_sets');
    final hasLegacyCourses = await _tableExists(db, 'courses');
    final hasLegacySlots = await _tableExists(db, 'time_slots');

    final legacySets = hasLegacySets
        ? await db.query('schedule_sets', orderBy: 'sortOrder ASC')
        : <Map<String, dynamic>>[];

    final semesterIds = <String>{};
    if (legacySets.isEmpty) {
      final fallback = Semester(
        id: defaultSetId,
        name: '我的课表',
        semesterStart: defaultSemesterStart,
        sortOrder: 0,
        sync: sync,
      );
      await upsertRowSafe(db, 'semesters', fallback.toMap());
      semesterIds.add(fallback.id);
    } else {
      for (final row in legacySets) {
        final rawId = (row['id'] as String?)?.trim();
        final semId = (rawId == null || rawId.isEmpty) ? uuid.v4() : rawId;
        final semester = Semester(
          id: semId,
          name: (row['name'] as String?)?.trim().isNotEmpty == true
              ? (row['name'] as String).trim()
              : '我的课表',
          semesterStart:
              DateTime.tryParse(row['semesterStart'] as String? ?? '') ??
              defaultSemesterStart,
          sortOrder: row['sortOrder'] as int? ?? 0,
          sync: sync,
        );
        await upsertRowSafe(db, 'semesters', semester.toMap());
        semesterIds.add(semId);
      }
    }

    // 迁移时间段：每个学期获得一份独立的作息配置
    final legacySlots = hasLegacySlots
        ? await db.query('time_slots', orderBy: 'period ASC')
        : <Map<String, dynamic>>[];
    final sourceSlots = legacySlots.isEmpty
        ? defaultTimeSlots
        : legacySlots.map(TimeSlot.fromMap).toList();

    for (final semId in semesterIds) {
      for (final slot in sourceSlots) {
        final item = SemesterTimeSlot(
          id: 'slot_${semId}_${slot.period}',
          semesterId: semId,
          period: slot.period,
          startTime: slot.startTime,
          endTime: slot.endTime,
          sync: sync,
        );
        await upsertRowSafe(db, 'semester_time_slots', item.toMap());
      }
    }

    // 迁移课程：按 (semesterId, courseName) 归并成 Subject，保留每条原记录为 ScheduleSlot
    if (hasLegacyCourses) {
      final legacyCourses = await db.query('courses');
      final defaultSemesterId = semesterIds.first;
      final subjectKeyToId = <String, String>{};

      for (final row in legacyCourses) {
        final course = Course.fromMap(row);
        final semId = semesterIds.contains(course.scheduleSetId)
            ? course.scheduleSetId
            : defaultSemesterId;
        final normalizedName = course.name.trim().isEmpty
            ? '未命名课程'
            : course.name.trim();
        final subjectKey = '$semId||$normalizedName';

        var subjectId = subjectKeyToId[subjectKey];
        if (subjectId == null) {
          subjectId = uuid.v4();
          subjectKeyToId[subjectKey] = subjectId;
          final subject = Subject(
            id: subjectId,
            semesterId: semId,
            name: normalizedName,
            teacher: course.teacher.trim(),
            colorValue: course.colorValue,
            note: course.note.trim(),
            sync: sync,
          );
          await upsertRowSafe(db, 'subjects', subject.toMap());
        }

        final slotId = course.id.trim().isEmpty ? uuid.v4() : course.id.trim();
        final slot = ScheduleSlot(
          id: slotId,
          subjectId: subjectId,
          day: course.day.clamp(1, 7),
          startPeriod: course.startPeriod < 1 ? 1 : course.startPeriod,
          duration: course.duration < 1 ? 1 : course.duration,
          room: course.room.trim(),
          activeWeeks: course.activeWeeks.isEmpty
              ? List<int>.generate(maxWeekCount, (i) => i + 1)
              : course.activeWeeks,
          reminderMinutesBefore: course.reminderMinutesBefore,
          sync: sync,
        );
        await upsertRowSafe(db, 'schedule_slots', slot.toMap());
      }
    }

    // 清理旧版冗余表，确立 v5 单数据源
    if (hasLegacyCourses) await db.execute('DROP TABLE IF EXISTS courses');
    if (hasLegacySets) await db.execute('DROP TABLE IF EXISTS schedule_sets');
    if (hasLegacySlots) await db.execute('DROP TABLE IF EXISTS time_slots');

    await upsertRowSafe(db, 'sync_meta', {
      'key': 'migrated_from_v4_at',
      'value': now.toIso8601String(),
    }, conflictColumn: 'key');
  }

  static Future<bool> _tableExists(DatabaseExecutor db, String name) async {
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
      [name],
    );
    return rows.isNotEmpty;
  }

  /// 辅助方法：规范化 JSON 字段中的数组/对象列并按白名单过滤未知列（用于服务端同步数据落库）。
  static Map<String, dynamic> normalizeRemoteRow(
    String table,
    Map<String, dynamic> row,
  ) {
    final allowed = allowedColumnsByTable[table];
    final normalized = <String, dynamic>{};
    for (final entry in row.entries) {
      if (allowed == null || allowed.contains(entry.key)) {
        normalized[entry.key] = entry.value;
      }
    }
    normalized['sync_status'] = SyncStatus.synced.code;
    final remoteUpdated = normalized['updated_at']?.toString() ?? '';
    if (remoteUpdated.isNotEmpty) {
      normalized['server_updated_at'] = remoteUpdated;
    }
    if (table == 'schedule_slots' && normalized['active_weeks'] is List) {
      normalized['active_weeks'] = jsonEncode(normalized['active_weeks']);
    }
    if (table == 'quiz_questions' && normalized['options'] is Map) {
      normalized['options'] = jsonEncode(normalized['options']);
    }
    if (table == 'task_events' && normalized['is_done'] is bool) {
      normalized['is_done'] = (normalized['is_done'] as bool) ? 1 : 0;
    }
    if (table == 'course_notes' && normalized['is_pinned'] is bool) {
      normalized['is_pinned'] = (normalized['is_pinned'] as bool) ? 1 : 0;
    }
    if (table == 'quiz_attempts' && normalized['is_wrong'] is bool) {
      normalized['is_wrong'] = (normalized['is_wrong'] as bool) ? 1 : 0;
    }
    return normalized;
  }

  static final RegExp _hhmmPattern = RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$');

  /// 校验规范化后的远端行是否满足核心业务范围约束（与服务端 PostgreSQL CHECK 保持一致，P2-4.4）。
  static bool isValidRemoteRow(String table, Map<String, dynamic> row) {
    final id = row['id'];
    if (id is! String || id.trim().isEmpty) return false;
    final deletedAt = row['deleted_at'];
    // 软删除墓碑只要求具备有效主键与时间戳
    if (deletedAt is String && deletedAt.trim().isNotEmpty) return true;

    int? asInt(dynamic v) => v is int ? v : (v is num ? v.toInt() : null);

    switch (table) {
      case 'semesters':
        final name = row['name'];
        final maxWeeks = asInt(row['max_weeks']) ?? 25;
        final sortOrder = asInt(row['sort_order']) ?? 0;
        return name is String &&
            name.trim().isNotEmpty &&
            maxWeeks >= 1 &&
            maxWeeks <= 52 &&
            sortOrder >= 0;
      case 'semester_time_slots':
        final period = asInt(row['period']);
        final start = row['start_time'];
        final end = row['end_time'];
        return period != null &&
            period >= 1 &&
            period <= 48 &&
            start is String &&
            end is String &&
            _hhmmPattern.hasMatch(start) &&
            _hhmmPattern.hasMatch(end) &&
            end.compareTo(start) > 0;
      case 'subjects':
        final name = row['name'];
        final semId = row['semester_id'];
        return name is String &&
            name.trim().isNotEmpty &&
            semId is String &&
            semId.trim().isNotEmpty;
      case 'schedule_slots':
        final day = asInt(row['day']);
        final startPeriod = asInt(row['start_period']);
        final duration = asInt(row['duration']);
        final reminder = asInt(row['reminder_minutes_before']) ?? 15;
        final weeksRaw = row['active_weeks'];
        var validWeeksJson = false;
        if (weeksRaw is String) {
          try {
            validWeeksJson = jsonDecode(weeksRaw) is List;
          } catch (_) {}
        }
        return day != null &&
            day >= 1 &&
            day <= 7 &&
            startPeriod != null &&
            startPeriod >= 1 &&
            startPeriod <= 48 &&
            duration != null &&
            duration >= 1 &&
            duration <= 48 &&
            startPeriod + duration - 1 <= 48 &&
            reminder >= 0 &&
            reminder <= 1440 &&
            validWeeksJson;
      case 'task_events':
        final title = row['title'];
        final kind = row['kind'];
        final reminder = asInt(row['reminder_minutes_before']) ?? 60;
        return title is String &&
            title.trim().isNotEmpty &&
            (kind == 'ddl' || kind == 'exam') &&
            reminder >= 0 &&
            reminder <= 43200;
      case 'course_notes':
        final title = row['title'];
        final subjectId = row['subject_id'];
        return title is String &&
            subjectId is String &&
            subjectId.trim().isNotEmpty;
      case 'quiz_questions':
        final kind = row['kind'];
        final stem = row['stem'];
        final answer = row['answer'];
        final optionsRaw = row['options'];
        var validOptionsJson = false;
        if (optionsRaw is String) {
          try {
            validOptionsJson = jsonDecode(optionsRaw) is Map;
          } catch (_) {}
        }
        return (kind == 'single' ||
                kind == 'multi' ||
                kind == 'judge' ||
                kind == 'flashcard') &&
            stem is String &&
            stem.trim().isNotEmpty &&
            answer is String &&
            validOptionsJson;
      case 'quiz_attempts':
        final qId = row['question_id'];
        final wrongCount = asInt(row['wrong_count']) ?? 0;
        final correctCount = asInt(row['correct_count']) ?? 0;
        return qId is String &&
            qId.trim().isNotEmpty &&
            wrongCount >= 0 &&
            correctCount >= 0;
      default:
        return true;
    }
  }
}

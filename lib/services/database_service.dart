import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../models/ai/ai_action_plan.dart';
import '../models/ai/ai_chat_models.dart';
import '../models/course.dart';
import '../models/schedule_set.dart';
import '../models/time_slot.dart';
import '../models/workspace/workspace_models.dart';
import '../utils/constants.dart';
import 'ai_target_resolver.dart';
import 'database_schema.dart';
import 'schedule_data_validator.dart';
import 'server_contracts.dart';
import 'wakeup_bin_parser.dart';

/// 本地安全恢复点元信息（供恢复点管理面板展示摘要与执行一键回滚）。
@immutable
class LocalRestorePointInfo {
  const LocalRestorePointInfo({
    required this.path,
    required this.fileName,
    required this.createdAt,
    required this.sizeBytes,
    required this.isValid,
    this.semestersCount = 0,
    this.subjectsCount = 0,
    this.slotsCount = 0,
    this.tasksCount = 0,
    this.notesCount = 0,
    this.questionsCount = 0,
    this.errorMessage,
  });

  final String path;
  final String fileName;
  final DateTime createdAt;
  final int sizeBytes;
  final bool isValid;
  final int semestersCount;
  final int subjectsCount;
  final int slotsCount;
  final int tasksCount;
  final int notesCount;
  final int questionsCount;
  final String? errorMessage;
}

/// 本地优先（Local-First）数据库服务（SQLite Schema v8）。
///
/// 底层采用单数据源的 v8 同步表结构（`semesters` / `subjects` / `schedule_slots` /
/// `semester_time_slots` / `task_events` / `course_notes` / `quiz_questions` /
/// `quiz_attempts` + `sync_meta`），同时保留面向现有 UI 与小部件的 `Course` 投影接口，
/// 并内置账号数据认领与增量云同步原语。
class _CachedOwner {
  const _CachedOwner(this.value);
  final String? value;
}

class DatabaseService {
  static final Expando<_CachedOwner> _ownerCache = Expando<_CachedOwner>(
    'db_current_owner',
  );
  static Database? _sharedDatabase;
  static final DatabaseService _instance = DatabaseService._internal();

  factory DatabaseService() => _instance;
  DatabaseService._internal() : _injectedDb = null, _openDbOverride = null;

  /// 测试专用构造：直接注入内存 SQLite 数据库，不触碰本机磁盘。
  @visibleForTesting
  DatabaseService.withDatabase(Database db)
    : _injectedDb = db,
      _openDbOverride = null;

  /// 测试专用构造：自定义异步建库回调，用于验证初始化失败后可自动清缓存并重试（P2-4.4）。
  @visibleForTesting
  DatabaseService.withOpener(Future<Database> Function() openDbOverride)
    : _injectedDb = null,
      _openDbOverride = openDbOverride;

  final Database? _injectedDb;
  final Future<Database> Function()? _openDbOverride;
  Database? _instanceDb;
  Future<Database>? _initDbFuture;

  Future<Database> get database async {
    if (_injectedDb != null) return _injectedDb;
    if (_openDbOverride != null) {
      if (_instanceDb != null && _instanceDb!.isOpen) return _instanceDb!;
      final future = _initDbFuture ??= _openDbOverride();
      try {
        final db = await future;
        _instanceDb = db;
        return db;
      } catch (_) {
        if (identical(_initDbFuture, future)) {
          _initDbFuture = null;
        }
        rethrow;
      }
    }
    if (_sharedDatabase != null && _sharedDatabase!.isOpen) {
      return _sharedDatabase!;
    }
    final future = _initDbFuture ??= _initDatabase();
    try {
      final db = await future;
      _sharedDatabase = db;
      return db;
    } catch (_) {
      // 初始化失败必须清除失败 Future 缓存，确保后续操作可重试恢复（P2-4.4）
      if (identical(_initDbFuture, future)) {
        _initDbFuture = null;
      }
      rethrow;
    }
  }

  Future<Database> _initDatabase() async {
    final path = await resolveDatabaseFilePath();
    return openDatabase(
      path,
      version: WorkspaceDatabaseSchema.version,
      onConfigure: onConfigure,
      onCreate: onCreate,
      onUpgrade: onUpgrade,
      onOpen: onOpen,
    );
  }

  @visibleForTesting
  Future<void> onOpen(Database db) async {
    await WorkspaceDatabaseSchema.ensurePerformanceIndexes(db);
    await WorkspaceDatabaseSchema.ensureUniqueConstraints(db);
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    await WorkspaceDatabaseSchema.ensureV8Columns(db);
  }

  static Future<void> _quarantineIfCorrupt(String targetPath) async {
    final targetFile = File(targetPath);
    if (!await targetFile.exists()) return;
    final targetLen = await targetFile.length();
    // DATA-07：非空但魔数头损坏/截断的文件也必须隔离，否则直接 openDatabase 报 SQLITE_NOTADB 永久无法启动
    final isCorruptTarget =
        targetLen == 0 ||
        !await _hasSqliteHeader(targetFile) ||
        !await _verifySqliteIntegrity(targetPath);
    if (!isCorruptTarget) return;
    final quarantinePath =
        '$targetPath.corrupt.${DateTime.now().millisecondsSinceEpoch}';
    try {
      await targetFile.rename(quarantinePath);
      await _deleteFileQuietly('$targetPath-wal');
      await _deleteFileQuietly('$targetPath-shm');
      debugPrint('Quarantined corrupt SQLite database to $quarantinePath');
    } catch (e) {
      debugPrint('Failed to quarantine corrupt DB: $e');
    }
  }

  static const List<int> _sqliteMagicHeader = <int>[
    0x53, 0x51, 0x4C, 0x69, 0x74, 0x65, 0x20, 0x66,
    0x6F, 0x72, 0x6D, 0x61, 0x74, 0x20, 0x33, 0x00,
  ];

  /// 解析跨平台安全持久化数据库路径：
  /// - Android / iOS / macOS：沿用标准 `getDatabasesPath()/schedule.db`，并在打开前执行损坏库自动隔离；
  /// - Windows（非测试环境）：落盘到 `%APPDATA%\...\schedule.db`（`getApplicationSupportDirectory`），
  ///   避免独立 Release `.exe` 在只读安装目录或不同工作目录启动时丢失数据，
  ///   并通过 `VACUUM INTO` + `PRAGMA integrity_check` + 同目录原子 `rename`
  ///   无损迁移旧版数据库（绝不复制 `-shm` 共享内存索引，且自动隔离损坏或 0 字节的目标文件）。
  @visibleForTesting
  static Future<String> resolveDatabaseFilePath({
    Future<String> Function()? appSupportDirResolver,
    Future<String> Function()? legacyDbDirResolver,
    bool? forceWindowsMode,
    bool? forceIntegrityCheck,
  }) async {
    final isTestEnv =
        !kReleaseMode && Platform.environment.containsKey('FLUTTER_TEST');
    final isWindowsApp = forceWindowsMode ?? (Platform.isWindows && !isTestEnv);
    if (!isWindowsApp) {
      final dbPath = await (legacyDbDirResolver ?? getDatabasesPath)();
      final targetPath = join(dbPath, 'schedule.db');
      if (forceIntegrityCheck ?? !isTestEnv) {
        await _quarantineIfCorrupt(targetPath);
      }
      return targetPath;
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

    // 若目标库为空文件或 SQLite 文件已损坏，先隔离再尝试从旧库无损恢复
    await _quarantineIfCorrupt(targetPath);

    if (!await targetFile.exists()) {
      String? tempPath;
      try {
        final legacyDir = await (legacyDbDirResolver ?? getDatabasesPath)();
        final legacyFile = File(join(legacyDir, 'schedule.db'));
        final isSamePath =
            normalize(legacyFile.path).toLowerCase() ==
            normalize(targetFile.path).toLowerCase();
        if (!isSamePath && await legacyFile.exists()) {
          tempPath = join(
            dbDir.path,
            'schedule.db.migrating.${DateTime.now().microsecondsSinceEpoch}.tmp',
          );
          if (await _hasSqliteHeader(legacyFile)) {
            final legacyDb = await openDatabase(
              legacyFile.path,
              singleInstance: false,
            );
            try {
              final escapedTemp = tempPath.replaceAll("'", "''");
              await legacyDb.execute("VACUUM INTO '$escapedTemp'");
            } finally {
              await legacyDb.close();
            }
            final intact = await _verifySqliteIntegrity(tempPath);
            if (!intact) {
              throw StateError('迁移后的 SQLite 完整性校验失败');
            }
          } else {
            // 非 SQLite 占位文件（如单元测试桩）：同样经临时文件原子重命名，且绝不拷贝 -shm
            await legacyFile.copy(tempPath);
          }

          await _deleteFileQuietly('$targetPath-wal');
          await _deleteFileQuietly('$targetPath-shm');
          await File(tempPath).rename(targetPath);
          tempPath = null;
          debugPrint('Atomically migrated Windows SQLite database to $targetPath');
        }
      } catch (e) {
        if (tempPath != null) {
          await _deleteFileQuietly(tempPath);
          await _deleteFileQuietly('$tempPath-wal');
          await _deleteFileQuietly('$tempPath-shm');
        }
        debugPrint('Legacy Windows DB migration skipped: $e');
      }
    }
    return targetPath;
  }

  static Future<bool> _hasSqliteHeader(File file) async {
    try {
      if (await file.length() < _sqliteMagicHeader.length) return false;
      final raf = await file.open();
      try {
        final bytes = await raf.read(_sqliteMagicHeader.length);
        if (bytes.length < _sqliteMagicHeader.length) return false;
        for (var i = 0; i < _sqliteMagicHeader.length; i++) {
          if (bytes[i] != _sqliteMagicHeader[i]) return false;
        }
        return true;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _verifySqliteIntegrity(String dbPath) async {
    Database? db;
    try {
      db = await openDatabase(dbPath, readOnly: true, singleInstance: false);
      final rows = await db.rawQuery('PRAGMA integrity_check');
      if (rows.length != 1) return false;
      final value = rows.first.values.first?.toString().trim().toLowerCase();
      return value == 'ok';
    } catch (_) {
      return false;
    } finally {
      if (db != null) {
        try {
          await db.close();
        } catch (_) {}
      }
    }
  }

  static Future<void> _deleteFileQuietly(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) {
        await f.delete();
      }
    } catch (_) {}
  }

  @visibleForTesting
  static Future<void> onConfigure(Database db) async {
    await db.execute('PRAGMA foreign_keys = ON');
  }

  @visibleForTesting
  static Future<void> onCreate(Database db, int version) async {
    await WorkspaceDatabaseSchema.createV5Tables(db);
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    await WorkspaceDatabaseSchema.ensureV8Columns(db);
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
    if (oldVersion < 6) {
      await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    }
    if (oldVersion < 7) {
      await WorkspaceDatabaseSchema.upgradeAiChatTablesToV7(db);
    }
    if (oldVersion < 8) {
      await WorkspaceDatabaseSchema.upgradeToV8(db);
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
    await WorkspaceDatabaseSchema.upsertRowSafe(db, 'sync_meta', {
      'key': key,
      'value': value,
    }, conflictColumn: 'key');
    if (key == 'current_owner_id') {
      _ownerCache[db] = _CachedOwner(value);
    }
  }

  Future<String?> getCurrentOwnerId() async {
    final db = await database;
    final cached = _ownerCache[db];
    if (cached != null) return cached.value;
    final value = await getSyncMeta('current_owner_id');
    _ownerCache[db] = _CachedOwner(value);
    return value;
  }

  /// 退出账号或切换云端端点时清除活跃 owner，确保后续游客写入不再挂到旧账号名下（P1-04）。
  Future<void> clearCurrentOwnerId() async {
    final db = await database;
    await db.delete(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['current_owner_id'],
    );
    _ownerCache[db] = const _CachedOwner(null);
  }

  /// 确保已登录账号至少拥有一个归属自己的活跃学期（防止在共享设备上登录账号 B 时无可用学期或落入账号 A 的学期）。
  Future<Semester> ensureActiveSemesterForOwner(String ownerId) async {
    final db = await database;
    final rows = await db.query(
      'semesters',
      where: 'deleted_at IS NULL AND (owner_id = ? OR owner_id IS NULL)',
      whereArgs: [ownerId],
      orderBy: 'sort_order ASC, created_at ASC',
      limit: 1,
    );
    if (rows.isNotEmpty) {
      return Semester.fromMap(rows.first);
    }

    final sync = SyncMetadata.now(ownerId: ownerId);
    final fresh = Semester(
      id: const Uuid().v4(),
      name: '我的课表',
      semesterStart: defaultSemesterStart,
      sortOrder: 0,
      sync: sync,
    );
    await db.transaction((txn) async {
      await WorkspaceDatabaseSchema.upsertRowSafe(
        txn,
        'semesters',
        fresh.toMap(),
      );
      for (final slot in defaultTimeSlots) {
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'semester_time_slots',
          SemesterTimeSlot(
            id: const Uuid().v4(),
            semesterId: fresh.id,
            period: slot.period,
            startTime: slot.startTime,
            endTime: slot.endTime,
            sync: sync,
          ).toMap(),
        );
      }
    });
    return fresh;
  }

  /// 生成活跃账号作用域 SQL 片段：
  /// - 已登录某账号时，仅可见该账号数据与未认领游客数据，彻底隔离同设备其他账号的数据；
  /// - 未登录离线模式（`ownerId == null`）保持本机全量可读，退出登录不丢失离线课表。
  static String _ownerFilterSql(String? ownerId, {String alias = ''}) {
    if (ownerId == null || ownerId.isEmpty) return '';
    final col = alias.isEmpty ? 'owner_id' : '$alias.owner_id';
    return ' AND ($col = ? OR $col IS NULL)';
  }

  /// 判断本机当前作用域是否仅包含首次安装种入且从未被用户修改过的空白默认种子（DATA-01）。
  Future<bool> isPristineDefaultWorkspace({String? forOwnerId}) async {
    final db = await database;
    final scopeWhere = (forOwnerId == null || forOwnerId.isEmpty)
        ? 'owner_id IS NULL'
        : '(owner_id IS NULL OR owner_id = ?)';
    final scopeArgs = (forOwnerId == null || forOwnerId.isEmpty)
        ? null
        : <Object?>[forOwnerId];

    final semRows = await db.query(
      'semesters',
      columns: ['id', 'name', 'max_weeks', 'sync_status', 'deleted_at', 'owner_id'],
      where: scopeWhere,
      whereArgs: scopeArgs,
    );
    if (semRows.length != 1) return false;
    final sem = semRows.first;
    if (sem['owner_id'] != null ||
        sem['id'] != defaultSetId ||
        sem['name'] != '我的课表' ||
        sem['deleted_at'] != null ||
        (sem['sync_status'] as int? ?? 1) != SyncStatus.synced.code ||
        ((sem['max_weeks'] as int?) ?? maxWeekCount) != maxWeekCount) {
      return false;
    }

    final dirtySlots = Sqflite.firstIntValue(
      await db.rawQuery(
        'SELECT COUNT(*) FROM semester_time_slots '
        'WHERE $scopeWhere AND (sync_status != 0 OR deleted_at IS NOT NULL OR owner_id IS NOT NULL)',
        scopeArgs,
      ),
    );
    if ((dirtySlots ?? 0) > 0) return false;

    for (final table in const [
      'subjects',
      'schedule_slots',
      'task_events',
      'course_notes',
      'quiz_questions',
      'quiz_attempts',
    ]) {
      final cnt = Sqflite.firstIntValue(
        await db.rawQuery(
          'SELECT COUNT(*) FROM $table WHERE $scopeWhere',
          scopeArgs,
        ),
      );
      if ((cnt ?? 0) > 0) return false;
    }
    return true;
  }

  /// 清理未认领的空白默认占位种子（当云端已有真实学期时调用，避免残留多余空课表，DATA-01）。
  Future<void> deletePristineDefaultSeed() async {
    final db = await database;
    if (!await isPristineDefaultWorkspace()) return;
    await db.transaction((txn) async {
      await txn.delete(
        'semester_time_slots',
        where: 'semester_id = ? AND owner_id IS NULL AND sync_status = 0',
        whereArgs: [defaultSetId],
      );
      await txn.delete(
        'semesters',
        where: 'id = ? AND owner_id IS NULL AND sync_status = 0',
        whereArgs: [defaultSetId],
      );
    });
  }

  /// 判断指定账号是否已有归属自己的活跃学期（用于区分新设备登录老账号 vs 全新空云端账号）。
  Future<bool> hasOwnedActiveSemesters(String ownerId) async {
    final db = await database;
    final cnt = Sqflite.firstIntValue(
      await db.rawQuery(
        'SELECT COUNT(*) FROM semesters WHERE owner_id = ? AND deleted_at IS NULL',
        [ownerId],
      ),
    );
    return (cnt ?? 0) > 0;
  }

  /// 共享设备切换账号时，安全清理其他账号已 100% 同步到云端的本地缓存行（DATA-02）：
  /// - 仅当另一个账号在本机没有任何待同步脏记录（`sync_status = 1`）时才按子→父顺序清除其缓存；
  /// - 若另一账号存在未同步离线修改，则保留其行不造成数据丢失（并由读写层与 `applyRemoteChanges` 严格隔离）。
  Future<int> purgeOtherOwnersCleanSyncedData(String activeOwnerId) async {
    final db = await database;
    final otherOwners = <String>{};
    for (final table in WorkspaceDatabaseSchema.syncableTables) {
      final rows = await db.rawQuery(
        'SELECT DISTINCT owner_id FROM $table '
        'WHERE owner_id IS NOT NULL AND owner_id != ?',
        [activeOwnerId],
      );
      for (final r in rows) {
        final owner = (r['owner_id'] as String?)?.trim() ?? '';
        if (owner.isNotEmpty) otherOwners.add(owner);
      }
    }
    if (otherOwners.isEmpty) return 0;

    var deletedTotal = 0;
    await db.transaction((txn) async {
      for (final other in otherOwners) {
        var dirtyCount = 0;
        for (final table in WorkspaceDatabaseSchema.syncableTables) {
          dirtyCount +=
              Sqflite.firstIntValue(
                await txn.rawQuery(
                  'SELECT COUNT(*) FROM $table WHERE owner_id = ? AND sync_status = ?',
                  [other, SyncStatus.dirty.code],
                ),
              ) ??
              0;
          if (dirtyCount > 0) break;
        }
        if (dirtyCount > 0) continue;

        for (final table in WorkspaceDatabaseSchema.syncableTables.reversed) {
          deletedTotal += await txn.delete(
            table,
            where: 'owner_id = ?',
            whereArgs: [other],
          );
        }
      }
    });
    return deletedTotal;
  }

  /// 计算严格晚于目标行现有 `updated_at` / `server_updated_at` 的单调 UTC 时间戳（DATA-06），
  /// 防止慢时钟设备上软删除或编辑因时间戳倒退而被服务端拒收导致数据“复活”。
  Future<String> _monotonicUtcIsoForQuery(
    DatabaseExecutor exec,
    String table,
    String where,
    List<Object?> whereArgs, {
    DateTime? clock,
  }) async {
    var next = (clock ?? DateTime.now()).toUtc();
    final rows = await exec.query(
      table,
      columns: ['updated_at', 'server_updated_at'],
      where: where,
      whereArgs: whereArgs,
    );
    for (final r in rows) {
      for (final col in const ['updated_at', 'server_updated_at']) {
        final parsed = DateTime.tryParse(r[col] as String? ?? '')?.toUtc();
        if (parsed != null && !next.isAfter(parsed)) {
          next = parsed.add(const Duration(milliseconds: 1));
        }
      }
    }
    return next.toIso8601String();
  }

  /// 单调时间戳软删除辅助方法（DATA-06）：自动确保新 `updated_at`/`deleted_at` 严格大于原记录时间戳。
  Future<int> _softDeleteRowsMonotonic(
    DatabaseExecutor exec,
    String table, {
    required String where,
    required List<Object?> whereArgs,
    DateTime? clock,
  }) async {
    final tsIso = await _monotonicUtcIsoForQuery(
      exec,
      table,
      where,
      whereArgs,
      clock: clock,
    );
    return exec.update(
      table,
      {
        'deleted_at': tsIso,
        'updated_at': tsIso,
        'sync_status': SyncStatus.dirty.code,
      },
      where: where,
      whereArgs: whereArgs,
    );
  }

  /// 用户登录账号后，将本机所有未归属（`owner_id IS NULL`）游客数据认领到该账号并标脏，准备上云。
  /// 保留每条记录真实的原始 `updated_at`（仅缺失时补齐），避免新登录把旧离线记录刷成 `nowUtc` 覆写远端新版（DATA-01）。
  Future<int> claimLocalDataForOwner(String ownerId, {DateTime? clock}) async {
    final db = await database;
    final fallbackIso = (clock ?? DateTime.now()).toUtc().toIso8601String();
    var updatedTotal = 0;

    await db.transaction((txn) async {
      for (final table in WorkspaceDatabaseSchema.syncableTables) {
        final count = await txn.rawUpdate(
          'UPDATE $table SET '
          'owner_id = ?, '
          "updated_at = COALESCE(NULLIF(updated_at, ''), ?), "
          'sync_status = ? '
          'WHERE owner_id IS NULL',
          [ownerId, fallbackIso, SyncStatus.dirty.code],
        );
        updatedTotal += count;
      }
      await WorkspaceDatabaseSchema.upsertRowSafe(txn, 'sync_meta', {
        'key': 'current_owner_id',
        'value': ownerId,
      }, conflictColumn: 'key');
    });
    _ownerCache[db] = _CachedOwner(ownerId);

    return updatedTotal;
  }

  /// 轻量级统计所有同步表中的待推送本地脏记录总数（与 [collectDirtyChanges] 使用完全一致的过滤条件，
  /// 仅在单次 SQL 中执行索引覆盖 `COUNT(*)`，避免反序列化全量行内容）。
  Future<int> countDirtyChanges({String? ownerId}) async {
    final db = await database;
    final where = ownerId == null
        ? 'sync_status = ?'
        : 'sync_status = ? AND (owner_id = ? OR owner_id IS NULL)';
    final subqueries = [
      for (final table in WorkspaceDatabaseSchema.syncableTables)
        '(SELECT COUNT(*) FROM $table WHERE $where)',
    ];
    final args = <Object?>[
      for (var i = 0; i < WorkspaceDatabaseSchema.syncableTables.length; i++) ...[
        SyncStatus.dirty.code,
        if (ownerId != null) ownerId,
      ],
    ];
    final rows = await db.rawQuery(
      'SELECT ${subqueries.join(' + ')} AS total',
      args,
    );
    return Sqflite.firstIntValue(rows) ?? 0;
  }

  /// 按外键父→子拓扑顺序收集所有待推送至服务器的本地脏记录（含软删除墓碑）。
  /// 每张表内严格按“软删除墓碑优先、再活动行”（`deleted_at IS NOT NULL` 优先）排序，
  /// 彻底避免 `semester_time_slots`/`quiz_attempts` 先推新行撞部分唯一索引 `23505`（VER-APP-02）。
  Future<SyncChangeSet> collectDirtyChanges({String? ownerId}) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureV8Columns(db);
    final tables = <String, List<Map<String, dynamic>>>{};
    const tombstoneFirstOrder =
        'CASE WHEN deleted_at IS NOT NULL THEN 0 ELSE 1 END ASC, updated_at ASC';

    for (final table in WorkspaceDatabaseSchema.syncableTables) {
      final rows = ownerId == null
          ? await db.query(
              table,
              where: 'sync_status = ?',
              whereArgs: [SyncStatus.dirty.code],
              orderBy: tombstoneFirstOrder,
            )
          : await db.query(
              table,
              where: 'sync_status = ? AND (owner_id = ? OR owner_id IS NULL)',
              whereArgs: [SyncStatus.dirty.code, ownerId],
              orderBy: tombstoneFirstOrder,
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

  /// 服务器确认落库后批量清除脏标记（兼容旧调用方）。
  Future<void> markRowsSynced(Map<String, List<String>> idsByTable) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureV8Columns(db);
    await db.transaction((txn) async {
      for (final entry in idsByTable.entries) {
        if (!WorkspaceDatabaseSchema.syncableTables.contains(entry.key)) {
          continue;
        }
        if (entry.value.isEmpty) continue;
        final placeholders = List.filled(entry.value.length, '?').join(',');
        await txn.rawUpdate(
          'UPDATE ${entry.key} '
          'SET sync_status = ?, server_updated_at = COALESCE(server_updated_at, updated_at) '
          'WHERE id IN ($placeholders)',
          [SyncStatus.synced.code, ...entry.value],
        );
      }
    });
  }

  /// 条件清脏（P1-03 + P1-06 + BE-03 + VER-AI-01）：
  /// - 仅当本地行 `updated_at` 仍与推送快照一致时才清除 `sync_status` 脏标，绝不吞掉推送在途期间的新编辑；
  /// - 若服务端返回了权威 `serverUpdatedAt`，同步回写 `updated_at` 与 `server_updated_at` 消除本机时钟偏移，
  ///   并同步通知 `AiUndoHistory` 追踪新服务端版本号，确保一键撤销在 4 秒自动云同步后仍有效。
  Future<int> markRowsSyncedConditional(
    Map<String, List<SyncRowAck>> acksByTable,
  ) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureV8Columns(db);
    var markedTotal = 0;
    final syncedNotifications =
        <({String table, String id, String expected, String serverTs})>[];

    await db.transaction((txn) async {
      for (final entry in acksByTable.entries) {
        final table = entry.key;
        if (!WorkspaceDatabaseSchema.syncableTables.contains(table)) {
          continue;
        }
        for (final ack in entry.value) {
          if (ack.conflictStale || ack.id.isEmpty) continue;
          final hasServerTs =
              ack.serverUpdatedAt != null && ack.serverUpdatedAt!.isNotEmpty;
          final values = <String, Object?>{
            'sync_status': SyncStatus.synced.code,
            if (hasServerTs) 'updated_at': ack.serverUpdatedAt!,
            if (hasServerTs) 'server_updated_at': ack.serverUpdatedAt!,
          };
          final updated = ack.expectedLocalUpdatedAt.isEmpty
              ? await txn.update(
                  table,
                  values,
                  where: 'id = ?',
                  whereArgs: [ack.id],
                )
              : await txn.update(
                  table,
                  values,
                  where: 'id = ? AND updated_at = ?',
                  whereArgs: [ack.id, ack.expectedLocalUpdatedAt],
                );
          markedTotal += updated;
          if (updated > 0 && hasServerTs) {
            syncedNotifications.add((
              table: table,
              id: ack.id,
              expected: ack.expectedLocalUpdatedAt,
              serverTs: ack.serverUpdatedAt!,
            ));
          }
        }
      }
    });

    for (final item in syncedNotifications) {
      AiUndoHistory.instance.recordSyncedRow(
        table: item.table,
        id: item.id,
        expectedLocalUpdatedAt: item.expected,
        serverUpdatedAt: item.serverTs,
      );
    }
    return markedTotal;
  }

  /// 应用服务端下发的增量变更，按父→子外键拓扑顺序执行 Last-Write-Wins（UTC `updated_at`）合并。
  /// - 严格校验行归属与父表归属，绝不跨账号覆写或挂接同设备其他账号的数据（DATA-02）；
  /// - 若并发 Pull 期间子表先于父表到达且传入 [missingParentsOut]/[deferredRowsOut]，记录缺失父记录供调用方补拉（DATA-05）；
  /// - 驱逐冲突本地作息槽/作答记录时按 `owner_id` 过滤并置 `sync_status = 1` + 单调时间戳（VER-APP-02）。
  Future<int> applyRemoteChanges(
    Map<String, List<Map<String, dynamic>>> remoteTables, {
    String? activeOwnerId,
    Map<String, Map<String, String>>? forceOverwriteExpectedUpdatedAtByTable,
    Map<String, Set<String>>? missingParentsOut,
    Map<String, List<Map<String, dynamic>>>? deferredRowsOut,
  }) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureV8Columns(db);
    var appliedCount = 0;

    await db.transaction((txn) async {
      // 记录本事务内因属于其他账号而被阻断的父表 ID，阻止其子行误挂到他账号父表下（DATA-02）
      final blockedParentIds = <String, Set<String>>{
        'semesters': <String>{},
        'subjects': <String>{},
        'quiz_questions': <String>{},
      };

      Future<bool> hasValidParent(
        String parentTable,
        String? parentId,
        String childTable,
        Map<String, dynamic> rawChildRow, {
        bool required = true,
      }) async {
        if (parentId == null || parentId.isEmpty) {
          return !required;
        }
        if (blockedParentIds[parentTable]?.contains(parentId) == true) {
          return false;
        }
        final parentRows = await txn.query(
          parentTable,
          columns: ['owner_id'],
          where: 'id = ?',
          whereArgs: [parentId],
          limit: 1,
        );
        if (parentRows.isEmpty) {
          if (missingParentsOut != null && deferredRowsOut != null) {
            missingParentsOut.putIfAbsent(parentTable, () => <String>{}).add(
              parentId,
            );
            deferredRowsOut
                .putIfAbsent(childTable, () => <Map<String, dynamic>>[])
                .add(rawChildRow);
            return false;
          }
          return true;
        }
        final parentOwner = parentRows.first['owner_id'] as String?;
        if (activeOwnerId != null &&
            parentOwner != null &&
            parentOwner.isNotEmpty &&
            parentOwner != activeOwnerId) {
          blockedParentIds[parentTable]?.add(parentId);
          return false;
        }
        return true;
      }

      for (final table in WorkspaceDatabaseSchema.syncableTables) {
        final rows = remoteTables[table];
        if (rows == null || rows.isEmpty) continue;
        final forceExpectedById = forceOverwriteExpectedUpdatedAtByTable?[table];

        for (final rawRow in rows) {
          final id = rawRow['id'] as String?;
          if (id == null || id.isEmpty) continue;
          final rowOwner = rawRow['owner_id'] as String?;
          if (activeOwnerId != null &&
              rowOwner != null &&
              rowOwner.isNotEmpty &&
              rowOwner != activeOwnerId) {
            continue;
          }
          final remoteUpdated = DateTime.tryParse(
            rawRow['updated_at'] as String? ?? '',
          )?.toUtc();

          final existing = await txn.query(
            table,
            columns: ['owner_id', 'updated_at', 'sync_status'],
            where: 'id = ?',
            whereArgs: [id],
            limit: 1,
          );

          var shouldApply = true;
          if (existing.isNotEmpty) {
            final existingOwner = existing.first['owner_id'] as String?;
            if (activeOwnerId != null &&
                existingOwner != null &&
                existingOwner.isNotEmpty &&
                existingOwner != activeOwnerId) {
              // 该主键已归属同设备其他账号，禁止覆盖并登记阻断父表 ID（DATA-02）
              blockedParentIds[table]?.add(id);
              shouldApply = false;
            } else {
              final existingUpdatedRaw =
                  existing.first['updated_at'] as String? ?? '';
              final expectedForForce = forceExpectedById?[id];
              final matchesForceTarget =
                  expectedForForce != null &&
                  (expectedForForce.isEmpty ||
                      existingUpdatedRaw == expectedForForce);
              final localUpdated = DateTime.tryParse(
                existingUpdatedRaw,
              )?.toUtc();
              final localDirty =
                  (existing.first['sync_status'] as int? ?? 0) ==
                  SyncStatus.dirty.code;
              if (!matchesForceTarget &&
                  localDirty &&
                  localUpdated != null &&
                  (remoteUpdated == null ||
                      localUpdated.isAfter(remoteUpdated))) {
                // 本地存在更新的未同步修改，不覆盖
                shouldApply = false;
              }
            }
          }

          if (shouldApply) {
            final normalized = WorkspaceDatabaseSchema.normalizeRemoteRow(
              table,
              rawRow,
            );
            if (!WorkspaceDatabaseSchema.isValidRemoteRow(table, normalized)) {
              continue;
            }
            if (activeOwnerId != null &&
                (normalized['owner_id'] == null ||
                    (normalized['owner_id'] as String).isEmpty)) {
              normalized['owner_id'] = activeOwnerId;
            }

            // 校验父外键归属与存在性（防止跨账号挂接 DATA-02 及并发 Pull 孤儿子行崩溃 DATA-05）
            var parentOk = true;
            if (table == 'semester_time_slots' || table == 'subjects') {
              parentOk = await hasValidParent(
                'semesters',
                normalized['semester_id'] as String?,
                table,
                rawRow,
              );
            } else if (table == 'schedule_slots' ||
                table == 'course_notes' ||
                table == 'quiz_questions') {
              parentOk = await hasValidParent(
                'subjects',
                normalized['subject_id'] as String?,
                table,
                rawRow,
              );
            } else if (table == 'task_events') {
              parentOk = await hasValidParent(
                'semesters',
                normalized['semester_id'] as String?,
                table,
                rawRow,
              );
              if (parentOk && normalized['subject_id'] != null) {
                final subjOk = await hasValidParent(
                  'subjects',
                  normalized['subject_id'] as String?,
                  table,
                  rawRow,
                  required: false,
                );
                if (!subjOk) parentOk = false;
              }
            } else if (table == 'quiz_attempts') {
              parentOk = await hasValidParent(
                'quiz_questions',
                normalized['question_id'] as String?,
                table,
                rawRow,
              );
            }
            if (!parentOk) continue;

            // 避免远端同业务键但不同 id 的活动行撞上本地部分唯一索引（P2-4.4 + VER-APP-02 + DATA-02）
            final isActiveRemote =
                normalized['deleted_at'] == null ||
                (normalized['deleted_at'] is String &&
                    (normalized['deleted_at'] as String).trim().isEmpty);
            if (isActiveRemote && table == 'semester_time_slots') {
              final semId = normalized['semester_id'] as String?;
              final period = normalized['period'];
              if (semId != null && period != null) {
                await _softDeleteRowsMonotonic(
                  txn,
                  'semester_time_slots',
                  where:
                      'semester_id = ? AND period = ? AND id != ? AND deleted_at IS NULL'
                      '${_ownerFilterSql(activeOwnerId)}',
                  whereArgs: [
                    semId,
                    period,
                    id,
                    if (activeOwnerId != null) activeOwnerId,
                  ],
                );
              }
            } else if (isActiveRemote && table == 'quiz_attempts') {
              final qId = normalized['question_id'] as String?;
              if (qId != null) {
                await _softDeleteRowsMonotonic(
                  txn,
                  'quiz_attempts',
                  where:
                      'question_id = ? AND id != ? AND deleted_at IS NULL'
                      '${_ownerFilterSql(activeOwnerId)}',
                  whereArgs: [
                    qId,
                    id,
                    if (activeOwnerId != null) activeOwnerId,
                  ],
                );
              }
            }
            await WorkspaceDatabaseSchema.upsertRowSafe(txn, table, normalized);
            appliedCount++;
          }
        }
      }
    });

    return appliedCount;
  }

  /// 将冲突记录的本机快照写回本地数据库并标为脏，同时将 `server_updated_at` 对齐到最新服务端版本、
  /// `updated_at` 推进至严格晚于服务端与本地现有版本，以便下一次 `sync_push_batch` 以用户人工确认的版本覆盖云端（BE-03）。
  Future<bool> restoreConflictLocalSnapshot({
    required String table,
    required Map<String, dynamic> localSnapshot,
    String? serverUpdatedAtIso,
    String? activeOwnerId,
  }) async {
    if (!WorkspaceDatabaseSchema.syncableTables.contains(table)) {
      return false;
    }
    final id = localSnapshot['id']?.toString() ?? '';
    if (id.isEmpty) return false;

    final normalized = WorkspaceDatabaseSchema.normalizeRemoteRow(
      table,
      localSnapshot,
    );
    if (!WorkspaceDatabaseSchema.isValidRemoteRow(table, normalized)) {
      return false;
    }

    final db = await database;
    await WorkspaceDatabaseSchema.ensureV8Columns(db);
    var restored = false;
    await db.transaction((txn) async {
      final existing = await txn.query(
        table,
        columns: ['owner_id', 'updated_at', 'server_updated_at'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      DateTime? existingUpdated;
      String? existingServerUpdatedRaw;
      if (existing.isNotEmpty) {
        final existingOwner = existing.first['owner_id'] as String?;
        if (activeOwnerId != null &&
            existingOwner != null &&
            existingOwner.isNotEmpty &&
            existingOwner != activeOwnerId) {
          return;
        }
        existingUpdated = DateTime.tryParse(
          existing.first['updated_at'] as String? ?? '',
        )?.toUtc();
        existingServerUpdatedRaw =
            existing.first['server_updated_at'] as String?;
      }

      var nextUpdatedAt = DateTime.now().toUtc();
      final parsedServer = DateTime.tryParse(serverUpdatedAtIso ?? '')?.toUtc();
      if (parsedServer != null && !nextUpdatedAt.isAfter(parsedServer)) {
        nextUpdatedAt = parsedServer.add(const Duration(milliseconds: 1));
      }
      if (existingUpdated != null && !nextUpdatedAt.isAfter(existingUpdated)) {
        nextUpdatedAt = existingUpdated.add(const Duration(milliseconds: 1));
      }

      normalized['updated_at'] = nextUpdatedAt.toIso8601String();
      // BE-03：将 server_updated_at 指向已确认的最新云端版本，保证用户选择“保留本机并覆盖云端”通过条件锁校验
      final resolvedBaseServerTs =
          (serverUpdatedAtIso != null && serverUpdatedAtIso.isNotEmpty)
          ? serverUpdatedAtIso
          : (existingServerUpdatedRaw ?? existing.firstOrNull?['updated_at']);
      if (resolvedBaseServerTs != null &&
          resolvedBaseServerTs.toString().isNotEmpty) {
        normalized['server_updated_at'] = resolvedBaseServerTs.toString();
      }
      normalized['sync_status'] = SyncStatus.dirty.code;
      if (activeOwnerId != null && activeOwnerId.isNotEmpty) {
        normalized['owner_id'] = activeOwnerId;
      }

      final isActive =
          normalized['deleted_at'] == null ||
          (normalized['deleted_at'] is String &&
              (normalized['deleted_at'] as String).trim().isEmpty);
      if (isActive && table == 'semester_time_slots') {
        final semId = normalized['semester_id'] as String?;
        final period = normalized['period'];
        if (semId != null && period != null) {
          await _softDeleteRowsMonotonic(
            txn,
            'semester_time_slots',
            where:
                'semester_id = ? AND period = ? AND id != ? AND deleted_at IS NULL'
                '${_ownerFilterSql(activeOwnerId)}',
            whereArgs: [
              semId,
              period,
              id,
              if (activeOwnerId != null) activeOwnerId,
            ],
            clock: nextUpdatedAt,
          );
        }
      } else if (isActive && table == 'quiz_attempts') {
        final qId = normalized['question_id'] as String?;
        if (qId != null) {
          await _softDeleteRowsMonotonic(
            txn,
            'quiz_attempts',
            where:
                'question_id = ? AND id != ? AND deleted_at IS NULL'
                '${_ownerFilterSql(activeOwnerId)}',
            whereArgs: [
              qId,
              id,
              if (activeOwnerId != null) activeOwnerId,
            ],
            clock: nextUpdatedAt,
          );
        }
      }

      await WorkspaceDatabaseSchema.upsertRowSafe(txn, table, normalized);
      restored = true;
    });
    return restored;
  }

  // ============ v3 工作台领域 CRUD ============

  Future<List<Semester>> getSemesters() async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final rows = await db.query(
      'semesters',
      where: 'deleted_at IS NULL${_ownerFilterSql(ownerId)}',
      whereArgs: ownerId == null ? null : [ownerId],
      orderBy: 'sort_order ASC, created_at ASC',
    );
    return rows.map(Semester.fromMap).toList();
  }

  Future<Semester?> getSemester(String id) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final rows = await db.query(
      'semesters',
      where: 'id = ? AND deleted_at IS NULL${_ownerFilterSql(ownerId)}',
      whereArgs: [id, if (ownerId != null) ownerId],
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
    await WorkspaceDatabaseSchema.upsertRowSafe(
      db,
      'semesters',
      updated.toMap(),
    );
  }

  Future<void> softDeleteSemester(String semesterId) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    await db.transaction((txn) async {
      await _softDeleteSemesterInTxn(txn, semesterId, ownerId: ownerId);
    });
  }

  Future<void> _softDeleteSemesterInTxn(
    Transaction txn,
    String semesterId, {
    String? ownerId,
  }) async {
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];
    final subjects = await txn.query(
      'subjects',
      columns: ['id'],
      where: 'semester_id = ? AND deleted_at IS NULL$ownerSql',
      whereArgs: [semesterId, ...ownerArgs],
    );
    for (final row in subjects) {
      await _softDeleteSubjectInTxn(
        txn,
        row['id'] as String,
        ownerId: ownerId,
      );
    }
    await _softDeleteRowsMonotonic(
      txn,
      'task_events',
      where: 'semester_id = ? AND deleted_at IS NULL$ownerSql',
      whereArgs: [semesterId, ...ownerArgs],
    );
    await _softDeleteRowsMonotonic(
      txn,
      'semester_time_slots',
      where: 'semester_id = ? AND deleted_at IS NULL$ownerSql',
      whereArgs: [semesterId, ...ownerArgs],
    );
    await _softDeleteRowsMonotonic(
      txn,
      'semesters',
      where: 'id = ? AND deleted_at IS NULL$ownerSql',
      whereArgs: [semesterId, ...ownerArgs],
    );
  }

  Future<List<Subject>> getSubjectsBySemester(String semesterId) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final rows = await db.query(
      'subjects',
      where: 'semester_id = ? AND deleted_at IS NULL${_ownerFilterSql(ownerId)}',
      whereArgs: [semesterId, if (ownerId != null) ownerId],
      orderBy: 'name ASC',
    );
    return rows.map(Subject.fromMap).toList();
  }

  /// 一次聚合查询获取指定学期下每门课程的排课数、未完成 DDL 数、笔记数、题量与错题数，避免 N+1 查询。
  Future<Map<String, Map<String, int>>> getSubjectStatsBySemester(
    String semesterId,
  ) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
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
      WHERE s.semester_id = ? AND s.deleted_at IS NULL${_ownerFilterSql(ownerId, alias: 's')}
      ''',
      [semesterId, if (ownerId != null) ownerId],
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
    final ownerId = await getCurrentOwnerId();
    final rows = await db.query(
      'subjects',
      where: 'id = ? AND deleted_at IS NULL${_ownerFilterSql(ownerId)}',
      whereArgs: [id, if (ownerId != null) ownerId],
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
    await WorkspaceDatabaseSchema.upsertRowSafe(
      db,
      'subjects',
      updated.toMap(),
    );
  }

  Future<void> softDeleteSubject(String subjectId) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    await db.transaction((txn) async {
      await _softDeleteSubjectInTxn(txn, subjectId, ownerId: ownerId);
    });
  }

  Future<void> _softDeleteSubjectInTxn(
    Transaction txn,
    String subjectId, {
    String? ownerId,
  }) async {
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];
    await _softDeleteRowsMonotonic(
      txn,
      'schedule_slots',
      where: 'subject_id = ? AND deleted_at IS NULL$ownerSql',
      whereArgs: [subjectId, ...ownerArgs],
    );
    await _softDeleteRowsMonotonic(
      txn,
      'course_notes',
      where: 'subject_id = ? AND deleted_at IS NULL$ownerSql',
      whereArgs: [subjectId, ...ownerArgs],
    );
    final questions = await txn.query(
      'quiz_questions',
      columns: ['id'],
      where: 'subject_id = ? AND deleted_at IS NULL$ownerSql',
      whereArgs: [subjectId, ...ownerArgs],
    );
    for (final q in questions) {
      await _softDeleteRowsMonotonic(
        txn,
        'quiz_attempts',
        where: 'question_id = ? AND deleted_at IS NULL$ownerSql',
        whereArgs: [q['id'], ...ownerArgs],
      );
    }
    await _softDeleteRowsMonotonic(
      txn,
      'quiz_questions',
      where: 'subject_id = ? AND deleted_at IS NULL$ownerSql',
      whereArgs: [subjectId, ...ownerArgs],
    );
    final taskWhere = 'subject_id = ? AND deleted_at IS NULL$ownerSql';
    final taskArgs = [subjectId, ...ownerArgs];
    final taskTs = await _monotonicUtcIsoForQuery(
      txn,
      'task_events',
      taskWhere,
      taskArgs,
    );
    await txn.update(
      'task_events',
      {
        'subject_id': null,
        'updated_at': taskTs,
        'sync_status': SyncStatus.dirty.code,
      },
      where: taskWhere,
      whereArgs: taskArgs,
    );
    await _softDeleteRowsMonotonic(
      txn,
      'subjects',
      where: 'id = ? AND deleted_at IS NULL$ownerSql',
      whereArgs: [subjectId, ...ownerArgs],
    );
  }

  Future<List<ScheduleSlot>> getScheduleSlotsBySubject(String subjectId) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final rows = await db.query(
      'schedule_slots',
      where: 'subject_id = ? AND deleted_at IS NULL${_ownerFilterSql(ownerId)}',
      whereArgs: [subjectId, if (ownerId != null) ownerId],
      orderBy: 'day ASC, start_period ASC',
    );
    return rows.map(ScheduleSlot.fromMap).toList();
  }

  Future<void> upsertScheduleSlot(ScheduleSlot slot) async {
    final db = await database;
    final ownerId = slot.sync.ownerId ?? await getCurrentOwnerId();
    final updated = slot.copyWith(sync: slot.sync.markDirty(ownerId: ownerId));
    await WorkspaceDatabaseSchema.upsertRowSafe(
      db,
      'schedule_slots',
      updated.toMap(),
    );
  }

  Future<void> softDeleteScheduleSlot(String slotId) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    await _softDeleteRowsMonotonic(
      db,
      'schedule_slots',
      where: 'id = ? AND deleted_at IS NULL${_ownerFilterSql(ownerId)}',
      whereArgs: [slotId, if (ownerId != null) ownerId],
    );
  }

  // ---- DDL 与考试 ----

  Future<List<TaskEvent>> getTaskEvents({
    required String semesterId,
    String? subjectId,
    bool includeDone = true,
  }) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final whereParts = <String>['semester_id = ?', 'deleted_at IS NULL'];
    final args = <Object?>[semesterId];
    if (ownerId != null && ownerId.isNotEmpty) {
      whereParts.add('(owner_id = ? OR owner_id IS NULL)');
      args.add(ownerId);
    }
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
    await WorkspaceDatabaseSchema.upsertRowSafe(
      db,
      'task_events',
      updated.toMap(),
    );
  }

  Future<void> softDeleteTaskEvent(String id) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    await _softDeleteRowsMonotonic(
      db,
      'task_events',
      where: 'id = ? AND deleted_at IS NULL${_ownerFilterSql(ownerId)}',
      whereArgs: [id, if (ownerId != null) ownerId],
    );
  }

  // ---- 课程 Markdown 笔记 ----

  Future<List<CourseNote>> getNotesBySubject(String subjectId) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final rows = await db.query(
      'course_notes',
      where: 'subject_id = ? AND deleted_at IS NULL${_ownerFilterSql(ownerId)}',
      whereArgs: [subjectId, if (ownerId != null) ownerId],
      orderBy: 'is_pinned DESC, updated_at DESC',
    );
    return rows.map(CourseNote.fromMap).toList();
  }

  Future<List<CourseNote>> getNotesBySemester(String semesterId) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final rows = await db.rawQuery(
      '''
      SELECT n.* FROM course_notes n
      INNER JOIN subjects s ON n.subject_id = s.id
      WHERE s.semester_id = ? AND n.deleted_at IS NULL AND s.deleted_at IS NULL
      ${_ownerFilterSql(ownerId, alias: 'n')}
      ORDER BY n.is_pinned DESC, n.updated_at DESC
      ''',
      [semesterId, if (ownerId != null) ownerId],
    );
    return rows.map(CourseNote.fromMap).toList();
  }

  Future<void> upsertCourseNote(CourseNote note) async {
    final db = await database;
    final ownerId = note.sync.ownerId ?? await getCurrentOwnerId();
    final updated = note.copyWith(sync: note.sync.markDirty(ownerId: ownerId));
    await WorkspaceDatabaseSchema.upsertRowSafe(
      db,
      'course_notes',
      updated.toMap(),
    );
  }

  Future<void> softDeleteCourseNote(String id) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    await _softDeleteRowsMonotonic(
      db,
      'course_notes',
      where: 'id = ? AND deleted_at IS NULL${_ownerFilterSql(ownerId)}',
      whereArgs: [id, if (ownerId != null) ownerId],
    );
  }

  // ---- 课程题库与错题本 ----

  Future<List<QuizQuestion>> getQuizQuestionsBySubject(
    String subjectId, {
    String? chapter,
    bool wrongOnly = false,
  }) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    if (wrongOnly) {
      final rows = await db.rawQuery(
        '''
        SELECT q.* FROM quiz_questions q
        INNER JOIN quiz_attempts a ON a.question_id = q.id AND a.deleted_at IS NULL
        WHERE q.subject_id = ? AND q.deleted_at IS NULL AND a.is_wrong = 1
        ${chapter != null ? 'AND q.chapter = ?' : ''}
        ${_ownerFilterSql(ownerId, alias: 'q')}
        ORDER BY a.last_reviewed_at DESC
        ''',
        [
          subjectId,
          if (chapter != null) chapter,
          if (ownerId != null) ownerId,
        ],
      );
      return rows.map(QuizQuestion.fromMap).toList();
    }
    final where =
        'subject_id = ?${chapter != null ? ' AND chapter = ?' : ''} AND deleted_at IS NULL${_ownerFilterSql(ownerId)}';
    final args = <Object?>[
      subjectId,
      if (chapter != null) chapter,
      if (ownerId != null) ownerId,
    ];
    final rows = await db.query(
      'quiz_questions',
      where: where,
      whereArgs: args,
      orderBy: 'chapter ASC, created_at ASC',
    );
    return rows.map(QuizQuestion.fromMap).toList();
  }

  /// 查询指定学期下全部未删除的课程题目（供桌面 Ctrl+K 跨课程题库搜索使用）。
  Future<List<QuizQuestion>> getQuizQuestionsBySemester(
    String semesterId,
  ) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final rows = await db.rawQuery(
      '''
      SELECT q.* FROM quiz_questions q
      INNER JOIN subjects s ON q.subject_id = s.id
      WHERE s.semester_id = ? AND q.deleted_at IS NULL AND s.deleted_at IS NULL
      ${_ownerFilterSql(ownerId, alias: 'q')}
      ORDER BY s.name ASC, q.chapter ASC, q.created_at ASC
      ''',
      [semesterId, if (ownerId != null) ownerId],
    );
    return rows.map(QuizQuestion.fromMap).toList();
  }

  Future<void> insertQuizQuestions(List<QuizQuestion> questions) async {
    if (questions.isEmpty) return;
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    await db.transaction((txn) async {
      for (final q in questions) {
        final updated = q.copyWith(
          sync: q.sync.markDirty(ownerId: q.sync.ownerId ?? ownerId),
        );
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'quiz_questions',
          updated.toMap(),
        );
      }
    });
  }

  Future<void> upsertQuizQuestion(QuizQuestion question) async {
    await insertQuizQuestions([question]);
  }

  Future<void> softDeleteQuizQuestion(String id) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];
    await db.transaction((txn) async {
      await _softDeleteRowsMonotonic(
        txn,
        'quiz_questions',
        where: 'id = ? AND deleted_at IS NULL$ownerSql',
        whereArgs: [id, ...ownerArgs],
      );
      await _softDeleteRowsMonotonic(
        txn,
        'quiz_attempts',
        where: 'question_id = ? AND deleted_at IS NULL$ownerSql',
        whereArgs: [id, ...ownerArgs],
      );
    });
  }

  /// 按学期一次性查询全部未删除的刷题记录，按 `subject_id` 分组返回（供工作台预热全部科目待复习数，DATA-15）。
  Future<Map<String, Map<String, QuizAttempt>>> getQuizAttemptsBySemester(
    String semesterId,
  ) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final rows = await db.rawQuery(
      '''
      SELECT a.*, q.subject_id AS _subject_id FROM quiz_attempts a
      INNER JOIN quiz_questions q ON a.question_id = q.id
      INNER JOIN subjects s ON q.subject_id = s.id
      WHERE s.semester_id = ?
        AND s.deleted_at IS NULL
        AND q.deleted_at IS NULL
        AND a.deleted_at IS NULL
        ${_ownerFilterSql(ownerId, alias: 'q')}
      ORDER BY a.last_reviewed_at DESC
      ''',
      [semesterId, if (ownerId != null) ownerId],
    );
    final bySubject = <String, Map<String, QuizAttempt>>{};
    for (final row in rows) {
      final subjId = row['_subject_id'] as String?;
      if (subjId == null || subjId.isEmpty) continue;
      final attempt = QuizAttempt.fromMap(row);
      (bySubject[subjId] ??= <String, QuizAttempt>{}).putIfAbsent(
        attempt.questionId,
        () => attempt,
      );
    }
    return bySubject;
  }

  Future<Map<String, QuizAttempt>> getQuizAttemptsBySubject(
    String subjectId,
  ) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final rows = await db.rawQuery(
      '''
      SELECT a.* FROM quiz_attempts a
      INNER JOIN quiz_questions q ON a.question_id = q.id
      WHERE q.subject_id = ? AND q.deleted_at IS NULL AND a.deleted_at IS NULL
      ${_ownerFilterSql(ownerId, alias: 'q')}
      ORDER BY a.last_reviewed_at DESC
      ''',
      [subjectId, if (ownerId != null) ownerId],
    );
    final result = <String, QuizAttempt>{};
    for (final row in rows) {
      final attempt = QuizAttempt.fromMap(row);
      result.putIfAbsent(attempt.questionId, () => attempt);
    }
    return result;
  }

  Future<void> recordQuizAttempt({
    required String questionId,
    required bool correct,
    DateTime? clock,
  }) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    await db.transaction((txn) async {
      final existing = await txn.query(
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
      await WorkspaceDatabaseSchema.upsertRowSafe(
        txn,
        'quiz_attempts',
        next.toMap(),
      );
    });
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
      await WorkspaceDatabaseSchema.upsertRowSafe(
        txn,
        'semesters',
        semester.toMap(),
      );
      for (final slot in result.timeSlots) {
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'semester_time_slots',
          SemesterTimeSlot(
            id: slot.id,
            semesterId: semester.id,
            period: slot.period,
            startTime: slot.startTime,
            endTime: slot.endTime,
            sync: slot.sync.markDirty(ownerId: ownerId),
          ).toMap(),
        );
      }
      for (final subject in result.subjects) {
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'subjects',
          subject
              .copyWith(
                semesterId: semester.id,
                sync: subject.sync.markDirty(ownerId: ownerId),
              )
              .toMap(),
        );
      }
      for (final scheduleSlot in result.slots) {
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'schedule_slots',
          scheduleSlot
              .copyWith(sync: scheduleSlot.sync.markDirty(ownerId: ownerId))
              .toMap(),
        );
      }
    });

    return semester;
  }

  // ============ 向下兼容投影接口（供现有课表网格 / 小部件 / 通知平滑过渡） ============

  static const String _courseJoinSelect = '''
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
  ''';

  Future<List<ScheduleSet>> getScheduleSets() async {
    final semesters = await getSemesters();
    return semesters
        .map(
          (s) => ScheduleSet(
            id: s.id,
            name: s.name,
            semesterStart: s.semesterStart,
            sortOrder: s.sortOrder,
            maxWeeks: s.maxWeeks,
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
      maxWeeks: s.maxWeeks,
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
      maxWeeks: set.maxWeeks,
      sortOrder: set.sortOrder,
      sync: sync,
    );
    await db.transaction((txn) async {
      await WorkspaceDatabaseSchema.upsertRowSafe(
        txn,
        'semesters',
        semester.toMap(),
      );
      final existingSlots = await txn.query(
        'semester_time_slots',
        where: 'semester_id = ? AND deleted_at IS NULL',
        whereArgs: [semester.id],
        limit: 1,
      );
      if (existingSlots.isEmpty) {
        for (final slot in defaultTimeSlots) {
          await WorkspaceDatabaseSchema.upsertRowSafe(
            txn,
            'semester_time_slots',
            SemesterTimeSlot(
              id: const Uuid().v4(),
              semesterId: semester.id,
              period: slot.period,
              startTime: slot.startTime,
              endTime: slot.endTime,
              sync: sync,
            ).toMap(),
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
              maxWeeks: set.maxWeeks,
              sortOrder: set.sortOrder,
            ))
        .copyWith(
          name: set.name,
          semesterStart: set.semesterStart,
          maxWeeks: set.maxWeeks,
          sortOrder: set.sortOrder,
        );
    await upsertSemester(updated);
  }

  Future<void> deleteScheduleSet(String id) => softDeleteSemester(id);

  Future<List<Course>> _queryJoinedCourses({
    required String whereClause,
    List<Object?>? whereArgs,
    String orderBy = 'ORDER BY sl.day ASC, sl.start_period ASC',
    int? limit,
  }) async {
    final db = await database;
    final limitSql = limit == null ? '' : ' LIMIT $limit';
    final rows = await db.rawQuery(
      '$_courseJoinSelect WHERE $whereClause $orderBy$limitSql',
      whereArgs,
    );
    return rows.map(Course.fromMap).toList();
  }

  Future<List<Course>> getCoursesBySet(String setId) async {
    final ownerId = await getCurrentOwnerId();
    return _queryJoinedCourses(
      whereClause:
          'su.semester_id = ? AND su.deleted_at IS NULL AND sl.deleted_at IS NULL'
          '${_ownerFilterSql(ownerId, alias: 'su')}',
      whereArgs: [setId, if (ownerId != null) ownerId],
    );
  }

  Future<List<Course>> getCourses() async {
    final ownerId = await getCurrentOwnerId();
    return _queryJoinedCourses(
      whereClause:
          'su.deleted_at IS NULL AND sl.deleted_at IS NULL'
          '${_ownerFilterSql(ownerId, alias: 'su')}',
      whereArgs: ownerId == null ? null : [ownerId],
    );
  }

  Future<Course?> getCourse(String id) async {
    final ownerId = await getCurrentOwnerId();
    final courses = await _queryJoinedCourses(
      whereClause:
          'sl.id = ? AND su.deleted_at IS NULL AND sl.deleted_at IS NULL'
          '${_ownerFilterSql(ownerId, alias: 'su')}',
      whereArgs: [id, if (ownerId != null) ownerId],
      orderBy: '',
      limit: 1,
    );
    return courses.isEmpty ? null : courses.first;
  }

  Future<void> insertCourse(Course course) async {
    await insertCourses([course]);
  }

  Future<List<Course>> insertCourses(List<Course> courses) async {
    if (courses.isEmpty) return const [];
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final now = DateTime.now().toUtc();
    final sync = SyncMetadata.now(ownerId: ownerId, clock: now);
    final inserted = <Course>[];

    await db.transaction((txn) async {
      for (final course in courses) {
        final semId = course.scheduleSetId.isEmpty
            ? defaultSetId
            : course.scheduleSetId;
        final subject = await _findOrCreateSubjectInTxn(
          txn,
          semesterId: semId,
          course: course,
          sync: sync,
          ownerId: ownerId,
        );
        final slotId = course.id.isEmpty ? const Uuid().v4() : course.id;
        final slot = ScheduleSlot(
          id: slotId,
          subjectId: subject.id,
          day: course.day,
          startPeriod: course.startPeriod,
          duration: course.duration,
          room: course.room,
          activeWeeks: course.activeWeeks,
          reminderMinutesBefore: course.reminderMinutesBefore,
          sync: sync,
        );
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'schedule_slots',
          slot.toMap(),
        );
        // DATA-14：返回已有 Subject 的权威名称/教师/颜色/备注，保证内存列表与联表回读一致
        inserted.add(
          course.copyWith(
            id: slotId,
            subjectId: subject.id,
            name: subject.name,
            teacher: subject.teacher,
            colorValue: subject.colorValue,
            note: subject.note,
            scheduleSetId: semId,
          ),
        );
      }
    });
    return inserted;
  }

  // 更新课程。当 renameWholeSubject=true 时，同步重命名所属 Subject（保持同门课所有排课、笔记、DDL 与题库统一）。
  Future<void> updateCourse(
    Course course, {
    bool renameWholeSubject = false,
  }) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final now = DateTime.now().toUtc();
    final sync = SyncMetadata.now(ownerId: ownerId, clock: now);
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];

    await db.transaction((txn) async {
      final existingSlotRows = await txn.query(
        'schedule_slots',
        where: 'id = ?$ownerSql',
        whereArgs: [course.id, ...ownerArgs],
        limit: 1,
      );
      if (existingSlotRows.isEmpty) {
        final semId = course.scheduleSetId.isEmpty
            ? defaultSetId
            : course.scheduleSetId;
        final subject = await _findOrCreateSubjectInTxn(
          txn,
          semesterId: semId,
          course: course,
          sync: sync,
          ownerId: ownerId,
        );
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'schedule_slots',
          ScheduleSlot(
            id: course.id,
            subjectId: subject.id,
            day: course.day,
            startPeriod: course.startPeriod,
            duration: course.duration,
            room: course.room,
            activeWeeks: course.activeWeeks,
            reminderMinutesBefore: course.reminderMinutesBefore,
            sync: sync,
          ).toMap(),
        );
        return;
      }

      final existingSlot = ScheduleSlot.fromMap(existingSlotRows.first);
      final existingSubjectRows = await txn.query(
        'subjects',
        where: 'id = ?$ownerSql',
        whereArgs: [existingSlot.subjectId, ...ownerArgs],
        limit: 1,
      );

      var targetSubjectId = existingSlot.subjectId;
      if (existingSubjectRows.isNotEmpty) {
        final currentSubject = Subject.fromMap(existingSubjectRows.first);
        final newName = course.name.trim();
        if (currentSubject.name == newName) {
          // 同名更新：同步刷新课程元信息（启用单调时钟保护，DATA-06）
          await txn.update(
            'subjects',
            currentSubject
                .copyWith(
                  teacher: course.teacher.trim(),
                  colorValue: course.colorValue,
                  note: course.note.trim(),
                  sync: currentSubject.sync.markDirty(ownerId: ownerId),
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
              'WHERE subject_id = ? AND deleted_at IS NULL$ownerSql',
              [currentSubject.id, ...ownerArgs],
            ),
          );
          if (renameWholeSubject || (siblingCount ?? 0) <= 1) {
            await txn.update(
              'subjects',
              currentSubject
                  .copyWith(
                    name: newName,
                    teacher: course.teacher.trim(),
                    colorValue: course.colorValue,
                    note: course.note.trim(),
                    sync: currentSubject.sync.markDirty(ownerId: ownerId),
                  )
                  .toMap(),
              where: 'id = ?',
              whereArgs: [currentSubject.id],
            );
          } else {
            final nextSubject = await _findOrCreateSubjectInTxn(
              txn,
              semesterId: currentSubject.semesterId,
              course: course,
              sync: sync,
              ownerId: ownerId,
              ignoreCourseSubjectId: true,
            );
            targetSubjectId = nextSubject.id;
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
              sync: existingSlot.sync.markDirty(ownerId: ownerId),
            )
            .toMap(),
        where: 'id = ?',
        whereArgs: [course.id],
      );
    });
  }

  Future<void> deleteCourse(String id) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];
    await db.transaction((txn) async {
      final rows = await txn.query(
        'schedule_slots',
        columns: ['subject_id'],
        where: 'id = ? AND deleted_at IS NULL$ownerSql',
        whereArgs: [id, ...ownerArgs],
        limit: 1,
      );
      await _softDeleteRowsMonotonic(
        txn,
        'schedule_slots',
        where: 'id = ? AND deleted_at IS NULL$ownerSql',
        whereArgs: [id, ...ownerArgs],
      );
      if (rows.isEmpty) return;
      final subjectId = rows.first['subject_id'] as String;
      await _cleanupEmptySubjectInTxn(txn, subjectId, ownerId: ownerId);
    });
  }

  Future<void> deleteCoursesBySet(String setId) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];
    await db.transaction((txn) async {
      final subjects = await txn.query(
        'subjects',
        columns: ['id'],
        where: 'semester_id = ? AND deleted_at IS NULL$ownerSql',
        whereArgs: [setId, ...ownerArgs],
      );
      for (final row in subjects) {
        final subjectId = row['id'] as String;
        await _softDeleteRowsMonotonic(
          txn,
          'schedule_slots',
          where: 'subject_id = ? AND deleted_at IS NULL$ownerSql',
          whereArgs: [subjectId, ...ownerArgs],
        );
        await _cleanupEmptySubjectInTxn(txn, subjectId, ownerId: ownerId);
      }
    });
  }

  /// 仅当课程下已无排课、且没有任何笔记/题库/DDL 时才软删除 Subject，防止误删学习资料。
  Future<void> _cleanupEmptySubjectInTxn(
    Transaction txn,
    String subjectId, {
    String? ownerId,
  }) async {
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];
    final slotCount = Sqflite.firstIntValue(
      await txn.rawQuery(
        'SELECT COUNT(*) FROM schedule_slots WHERE subject_id = ? AND deleted_at IS NULL$ownerSql',
        [subjectId, ...ownerArgs],
      ),
    );
    if ((slotCount ?? 0) > 0) return;

    final noteCount = Sqflite.firstIntValue(
      await txn.rawQuery(
        'SELECT COUNT(*) FROM course_notes WHERE subject_id = ? AND deleted_at IS NULL$ownerSql',
        [subjectId, ...ownerArgs],
      ),
    );
    final quizCount = Sqflite.firstIntValue(
      await txn.rawQuery(
        'SELECT COUNT(*) FROM quiz_questions WHERE subject_id = ? AND deleted_at IS NULL$ownerSql',
        [subjectId, ...ownerArgs],
      ),
    );
    final taskCount = Sqflite.firstIntValue(
      await txn.rawQuery(
        'SELECT COUNT(*) FROM task_events WHERE subject_id = ? AND deleted_at IS NULL$ownerSql',
        [subjectId, ...ownerArgs],
      ),
    );
    if ((noteCount ?? 0) == 0 &&
        (quizCount ?? 0) == 0 &&
        (taskCount ?? 0) == 0) {
      await _softDeleteRowsMonotonic(
        txn,
        'subjects',
        where: 'id = ? AND deleted_at IS NULL$ownerSql',
        whereArgs: [subjectId, ...ownerArgs],
      );
    }
  }

  Future<Subject> _findOrCreateSubjectInTxn(
    Transaction txn, {
    required String semesterId,
    required Course course,
    required SyncMetadata sync,
    String? ownerId,
    bool ignoreCourseSubjectId = false,
  }) async {
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];
    final name = course.name.trim().isEmpty ? '未命名课程' : course.name.trim();
    if (!ignoreCourseSubjectId &&
        course.subjectId != null &&
        course.subjectId!.isNotEmpty) {
      final byId = await txn.query(
        'subjects',
        where: 'id = ? AND deleted_at IS NULL$ownerSql',
        whereArgs: [course.subjectId, ...ownerArgs],
        limit: 1,
      );
      if (byId.isNotEmpty) return Subject.fromMap(byId.first);
    }

    final existing = await txn.query(
      'subjects',
      where: 'semester_id = ? AND name = ? AND deleted_at IS NULL$ownerSql',
      whereArgs: [semesterId, name, ...ownerArgs],
      limit: 1,
    );
    if (existing.isNotEmpty) return Subject.fromMap(existing.first);

    final subject = Subject(
      id: const Uuid().v4(),
      semesterId: semesterId,
      name: name,
      teacher: course.teacher.trim(),
      colorValue: course.colorValue,
      note: course.note.trim(),
      sync: sync,
    );
    await WorkspaceDatabaseSchema.upsertRowSafe(
      txn,
      'subjects',
      subject.toMap(),
    );
    return subject;
  }

  // ============ 时间表 CRUD ============

  Future<List<TimeSlot>> getTimeSlots({String? semesterId}) async {
    final db = await database;
    final targetSemId = semesterId ?? await _resolveDefaultSemesterId(db);
    if (targetSemId == null) return List.from(defaultTimeSlots);
    final ownerId = await getCurrentOwnerId();

    final rows = await db.query(
      'semester_time_slots',
      where: 'semester_id = ? AND deleted_at IS NULL${_ownerFilterSql(ownerId)}',
      whereArgs: [targetSemId, if (ownerId != null) ownerId],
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
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];
    final now = DateTime.now().toUtc();

    await db.transaction((txn) async {
      final existing = await txn.query(
        'semester_time_slots',
        where: 'semester_id = ? AND period = ? AND deleted_at IS NULL$ownerSql',
        whereArgs: [targetSemId, slot.period, ...ownerArgs],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        final nextIso = await _monotonicUtcIsoForQuery(
          txn,
          'semester_time_slots',
          'id = ?',
          [existing.first['id']],
          clock: now,
        );
        await txn.update(
          'semester_time_slots',
          {
            'start_time': slot.startTime,
            'end_time': slot.endTime,
            'owner_id': existing.first['owner_id'] ?? ownerId,
            'updated_at': nextIso,
            'sync_status': SyncStatus.dirty.code,
          },
          where: 'id = ?',
          whereArgs: [existing.first['id']],
        );
      } else {
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'semester_time_slots',
          SemesterTimeSlot(
            id: const Uuid().v4(),
            semesterId: targetSemId,
            period: slot.period,
            startTime: slot.startTime,
            endTime: slot.endTime,
            sync: SyncMetadata.now(ownerId: ownerId, clock: now),
          ).toMap(),
        );
      }
    });
  }

  Future<void> saveTimeSlots(List<TimeSlot> slots, {String? semesterId}) async {
    final db = await database;
    final targetSemId = semesterId ?? await _resolveDefaultSemesterId(db);
    if (targetSemId == null) return;
    final ownerId = await getCurrentOwnerId();
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];
    final now = DateTime.now().toUtc();
    final sync = SyncMetadata.now(ownerId: ownerId, clock: now);

    await db.transaction((txn) async {
      await _softDeleteRowsMonotonic(
        txn,
        'semester_time_slots',
        where: 'semester_id = ? AND deleted_at IS NULL$ownerSql',
        whereArgs: [targetSemId, ...ownerArgs],
        clock: now,
      );
      for (final slot in slots) {
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'semester_time_slots',
          SemesterTimeSlot(
            id: const Uuid().v4(),
            semesterId: targetSemId,
            period: slot.period,
            startTime: slot.startTime,
            endTime: slot.endTime,
            sync: sync,
          ).toMap(),
        );
      }
    });
  }

  Future<String?> _resolveDefaultSemesterId(Database db) async {
    final ownerId = await getCurrentOwnerId();
    final rows = await db.query(
      'semesters',
      columns: ['id'],
      where: 'deleted_at IS NULL${_ownerFilterSql(ownerId)}',
      whereArgs: ownerId == null ? null : [ownerId],
      orderBy: 'sort_order ASC, created_at ASC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['id'] as String;
  }

  // ============ JSON 导出 / 导入（v3.0 全量 8 表工作台 + 向下兼容 v1.0 / v2.0） ============

  Future<String> exportToJson({String? activeSemesterId}) async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? null : <Object?>[ownerId];
    final semesterRows = await db.query(
      'semesters',
      where: 'deleted_at IS NULL$ownerSql',
      whereArgs: ownerArgs,
      orderBy: 'sort_order ASC, created_at ASC',
    );
    final activeSemIds = semesterRows.map((r) => r['id'] as String).toSet();

    // DATA-02：全部 8 张表均显式叠加 owner_id 过滤，彻底杜绝共享设备跨账号越权导出
    final rawTimeSlots = await db.query(
      'semester_time_slots',
      where: 'deleted_at IS NULL$ownerSql',
      whereArgs: ownerArgs,
      orderBy: 'semester_id ASC, period ASC',
    );
    final timeSlots = rawTimeSlots
        .where((r) => activeSemIds.contains(r['semester_id']))
        .map((r) => SemesterTimeSlot.fromMap(r))
        .toList();

    final rawSubjects = await db.query(
      'subjects',
      where: 'deleted_at IS NULL$ownerSql',
      whereArgs: ownerArgs,
      orderBy: 'semester_id ASC, name ASC',
    );
    final subjects = rawSubjects
        .where((r) => activeSemIds.contains(r['semester_id']))
        .map((r) => Subject.fromMap(r))
        .toList();
    final activeSubjectIds = subjects.map((s) => s.id).toSet();

    final rawScheduleSlots = await db.query(
      'schedule_slots',
      where: 'deleted_at IS NULL$ownerSql',
      whereArgs: ownerArgs,
      orderBy: 'subject_id ASC, day ASC, start_period ASC',
    );
    final scheduleSlots = rawScheduleSlots
        .where((r) => activeSubjectIds.contains(r['subject_id']))
        .map((r) => ScheduleSlot.fromMap(r))
        .toList();

    final rawTasks = await db.query(
      'task_events',
      where: 'deleted_at IS NULL$ownerSql',
      whereArgs: ownerArgs,
      orderBy: 'semester_id ASC, due_at ASC',
    );
    final taskEvents = rawTasks
        .where((r) => activeSemIds.contains(r['semester_id']))
        .map((r) {
          final task = TaskEvent.fromMap(r);
          if (task.subjectId != null &&
              !activeSubjectIds.contains(task.subjectId)) {
            return task.copyWith(clearSubject: true);
          }
          return task;
        })
        .toList();

    final rawNotes = await db.query(
      'course_notes',
      where: 'deleted_at IS NULL$ownerSql',
      whereArgs: ownerArgs,
      orderBy: 'subject_id ASC, is_pinned DESC, updated_at DESC',
    );
    final courseNotes = rawNotes
        .where((r) => activeSubjectIds.contains(r['subject_id']))
        .map((r) => CourseNote.fromMap(r))
        .toList();

    final rawQuestions = await db.query(
      'quiz_questions',
      where: 'deleted_at IS NULL$ownerSql',
      whereArgs: ownerArgs,
      orderBy: 'subject_id ASC, chapter ASC, created_at ASC',
    );
    final quizQuestions = rawQuestions
        .where((r) => activeSubjectIds.contains(r['subject_id']))
        .map((r) => QuizQuestion.fromMap(r))
        .toList();
    final activeQuestionIds = quizQuestions.map((q) => q.id).toSet();

    final rawAttempts = await db.query(
      'quiz_attempts',
      where: 'deleted_at IS NULL$ownerSql',
      whereArgs: ownerArgs,
      orderBy: 'question_id ASC, last_reviewed_at DESC',
    );
    final seenAttemptQuestions = <String>{};
    final quizAttempts = <QuizAttempt>[];
    for (final row in rawAttempts) {
      final qId = row['question_id'] as String?;
      if (qId == null ||
          !activeQuestionIds.contains(qId) ||
          !seenAttemptQuestions.add(qId)) {
        continue;
      }
      quizAttempts.add(QuizAttempt.fromMap(row));
    }

    final semesters = semesterRows.map(Semester.fromMap).toList();
    final resolvedActiveSemId =
        (activeSemesterId != null && activeSemIds.contains(activeSemesterId))
            ? activeSemesterId
            : (semesters.isNotEmpty ? semesters.first.id : null);

    final data = <String, dynamic>{
      'version': '3.0',
      'exportDate': DateTime.now().toUtc().toIso8601String(),
      'activeSemesterId': resolvedActiveSemId,
      'semesters': semesters
          .map(
            (s) => {
              'id': s.id,
              'name': s.name,
              'semester_start': s.semesterStart.toIso8601String(),
              'max_weeks': s.maxWeeks,
              'sort_order': s.sortOrder,
              'created_at': s.sync.createdAt.toUtc().toIso8601String(),
              'updated_at': s.sync.updatedAt.toUtc().toIso8601String(),
            },
          )
          .toList(),
      'semesterTimeSlots': timeSlots
          .map(
            (t) => {
              'id': t.id,
              'semester_id': t.semesterId,
              'period': t.period,
              'start_time': t.startTime,
              'end_time': t.endTime,
              'created_at': t.sync.createdAt.toUtc().toIso8601String(),
              'updated_at': t.sync.updatedAt.toUtc().toIso8601String(),
            },
          )
          .toList(),
      'subjects': subjects
          .map(
            (s) => {
              'id': s.id,
              'semester_id': s.semesterId,
              'name': s.name,
              'teacher': s.teacher,
              'color_value': s.colorValue,
              'note': s.note,
              'created_at': s.sync.createdAt.toUtc().toIso8601String(),
              'updated_at': s.sync.updatedAt.toUtc().toIso8601String(),
            },
          )
          .toList(),
      'scheduleSlots': scheduleSlots
          .map(
            (sl) => {
              'id': sl.id,
              'subject_id': sl.subjectId,
              'day': sl.day,
              'start_period': sl.startPeriod,
              'duration': sl.duration,
              'room': sl.room,
              'active_weeks': sl.activeWeeks,
              'reminder_minutes_before': sl.reminderMinutesBefore,
              'created_at': sl.sync.createdAt.toUtc().toIso8601String(),
              'updated_at': sl.sync.updatedAt.toUtc().toIso8601String(),
            },
          )
          .toList(),
      'taskEvents': taskEvents
          .map(
            (t) => {
              'id': t.id,
              'semester_id': t.semesterId,
              'subject_id': t.subjectId,
              'kind': t.kind.value,
              'title': t.title,
              'due_at': t.dueAt.toUtc().toIso8601String(),
              'location': t.location,
              'note': t.note,
              'is_done': t.isDone,
              'reminder_minutes_before': t.reminderMinutesBefore,
              'created_at': t.sync.createdAt.toUtc().toIso8601String(),
              'updated_at': t.sync.updatedAt.toUtc().toIso8601String(),
            },
          )
          .toList(),
      'courseNotes': courseNotes
          .map(
            (n) => {
              'id': n.id,
              'subject_id': n.subjectId,
              'title': n.title,
              'markdown': n.markdown,
              'is_pinned': n.isPinned,
              'created_at': n.sync.createdAt.toUtc().toIso8601String(),
              'updated_at': n.sync.updatedAt.toUtc().toIso8601String(),
            },
          )
          .toList(),
      'quizQuestions': quizQuestions
          .map(
            (q) => {
              'id': q.id,
              'subject_id': q.subjectId,
              'chapter': q.chapter,
              'kind': q.kind.value,
              'stem': q.stem,
              'options': q.options,
              'answer': q.answer,
              'explanation': q.explanation,
              'created_at': q.sync.createdAt.toUtc().toIso8601String(),
              'updated_at': q.sync.updatedAt.toUtc().toIso8601String(),
            },
          )
          .toList(),
      'quizAttempts': quizAttempts
          .map(
            (a) => {
              'id': a.id,
              'question_id': a.questionId,
              'is_wrong': a.isWrong,
              'wrong_count': a.wrongCount,
              'correct_count': a.correctCount,
              'last_reviewed_at': a.lastReviewedAt.toUtc().toIso8601String(),
              'created_at': a.sync.createdAt.toUtc().toIso8601String(),
              'updated_at': a.sync.updatedAt.toUtc().toIso8601String(),
            },
          )
          .toList(),
    };
    return const JsonEncoder.withIndent('  ').convert(data);
  }

  Future<Directory?> _resolveRestorePointDir({
    Future<String> Function()? restorePointDirResolver,
  }) async {
    if (kIsWeb) return null;
    if (restorePointDirResolver == null &&
        (_injectedDb != null ||
            (!kReleaseMode &&
                Platform.environment.containsKey('FLUTTER_TEST')))) {
      return null;
    }
    final baseDirPath =
        await (restorePointDirResolver ??
            () async => (await getApplicationSupportDirectory()).path)();
    return Directory(join(baseDirPath, 'backups'));
  }

  bool _isAllowedRestorePointFile(Directory backupDir, String filePath) {
    final trimmed = filePath.trim();
    if (trimmed.isEmpty) return false;
    final canonicalDir = canonicalize(backupDir.path);
    final canonicalFile = canonicalize(trimmed);
    if (!isWithin(canonicalDir, canonicalFile)) return false;
    final name = basename(canonicalFile);
    return name.startsWith('auto_restore_point_') && name.endsWith('.json');
  }

  static final RegExp _restorePointStampRegex = RegExp(
    r'^auto_restore_point_(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})_(\d{3})',
  );

  DateTime _parseRestorePointTime(String fileName, DateTime fallback) {
    final match = _restorePointStampRegex.firstMatch(fileName);
    if (match == null) return fallback;
    try {
      return DateTime(
        int.parse(match.group(1)!),
        int.parse(match.group(2)!),
        int.parse(match.group(3)!),
        int.parse(match.group(4)!),
        int.parse(match.group(5)!),
        int.parse(match.group(6)!),
        int.parse(match.group(7)!),
      );
    } catch (_) {
      return fallback;
    }
  }

  /// 判断当前账号作用域内是否存在需要保护的真实用户数据
  /// （任一有效课程、排课、DDL/考试、笔记、题库，或新建/自定义名称的学期）。
  Future<bool> hasUserWorkspaceData() async {
    final db = await database;
    final ownerId = await getCurrentOwnerId();
    final ownerSql = _ownerFilterSql(ownerId);
    final ownerArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];
    final rows = await db.rawQuery(
      '''
      SELECT
        (SELECT COUNT(*) FROM subjects WHERE deleted_at IS NULL$ownerSql) +
        (SELECT COUNT(*) FROM schedule_slots WHERE deleted_at IS NULL$ownerSql) +
        (SELECT COUNT(*) FROM task_events WHERE deleted_at IS NULL$ownerSql) +
        (SELECT COUNT(*) FROM course_notes WHERE deleted_at IS NULL$ownerSql) +
        (SELECT COUNT(*) FROM quiz_questions WHERE deleted_at IS NULL$ownerSql) +
        (SELECT CASE WHEN COUNT(*) > 1 THEN 1 ELSE 0 END FROM semesters WHERE deleted_at IS NULL$ownerSql) +
        (SELECT COUNT(*) FROM semesters WHERE deleted_at IS NULL AND (id != ? OR name != ?)$ownerSql)
        AS total
      ''',
      [
        ...ownerArgs,
        ...ownerArgs,
        ...ownerArgs,
        ...ownerArgs,
        ...ownerArgs,
        ...ownerArgs,
        defaultSetId,
        '我的课表',
        ...ownerArgs,
      ],
    );
    return (Sqflite.firstIntValue(rows) ?? 0) > 0;
  }

  /// 覆盖导入前自动将当前全量工作台数据落盘为安全恢复点（最多保留最近 [keepLatest] 份）。
  Future<String?> createAutoRestorePoint({
    Future<String> Function()? restorePointDirResolver,
    int keepLatest = 5,
  }) async {
    try {
      final backupDir = await _resolveRestorePointDir(
        restorePointDirResolver: restorePointDirResolver,
      );
      if (backupDir == null) return null;
      if (!await backupDir.exists()) {
        await backupDir.create(recursive: true);
      }

      final now = DateTime.now();
      final stamp =
          '${now.year.toString().padLeft(4, '0')}'
          '${now.month.toString().padLeft(2, '0')}'
          '${now.day.toString().padLeft(2, '0')}_'
          '${now.hour.toString().padLeft(2, '0')}'
          '${now.minute.toString().padLeft(2, '0')}'
          '${now.second.toString().padLeft(2, '0')}_'
          '${now.millisecond.toString().padLeft(3, '0')}';
      var targetPath = join(backupDir.path, 'auto_restore_point_$stamp.json');
      var suffix = 1;
      while (await File(targetPath).exists()) {
        targetPath = join(
          backupDir.path,
          'auto_restore_point_${stamp}_${suffix.toString().padLeft(2, '0')}.json',
        );
        suffix++;
      }
      final tempPath = '$targetPath.tmp';
      final jsonStr = await exportToJson();
      final tempFile = File(tempPath);
      await tempFile.writeAsString(jsonStr, flush: true);
      await tempFile.rename(targetPath);

      // 滚动清理超出上限的旧恢复点
      final existing = backupDir
          .listSync()
          .whereType<File>()
          .where((f) {
            final name = basename(f.path);
            return name.startsWith('auto_restore_point_') &&
                name.endsWith('.json');
          })
          .toList()
        ..sort((a, b) => basename(b.path).compareTo(basename(a.path)));
      if (existing.length > keepLatest) {
        for (final stale in existing.sublist(keepLatest)) {
          try {
            await stale.delete();
          } catch (_) {}
        }
      }
      return targetPath;
    } catch (e) {
      debugPrint('Auto restore point skipped: $e');
      return null;
    }
  }

  /// 列出本地安全恢复点（按时间倒序），损坏文件会安全标记 `isValid: false` 而不崩溃。
  Future<List<LocalRestorePointInfo>> listLocalRestorePoints({
    Future<String> Function()? restorePointDirResolver,
  }) async {
    final backupDir = await _resolveRestorePointDir(
      restorePointDirResolver: restorePointDirResolver,
    );
    if (backupDir == null || !await backupDir.exists()) {
      return const [];
    }

    final files = backupDir
        .listSync()
        .whereType<File>()
        .where((f) {
          final name = basename(f.path);
          return name.startsWith('auto_restore_point_') &&
              name.endsWith('.json');
        })
        .toList()
      ..sort((a, b) => basename(b.path).compareTo(basename(a.path)));

    final results = <LocalRestorePointInfo>[];
    for (final file in files) {
      try {
        final stat = await file.stat();
        final fileName = basename(file.path);
        final createdAt = _parseRestorePointTime(fileName, stat.modified);
        final content = await file.readAsString();
        try {
          final envelope = ScheduleDataValidator.parseAnyBackupJson(content);
          if (envelope.isV3) {
            final v3 = envelope.v3!;
            results.add(
              LocalRestorePointInfo(
                path: file.path,
                fileName: fileName,
                createdAt: createdAt,
                sizeBytes: stat.size,
                isValid: true,
                semestersCount: v3.semesters.length,
                subjectsCount: v3.subjects.length,
                slotsCount: v3.scheduleSlots.length,
                tasksCount: v3.taskEvents.length,
                notesCount: v3.courseNotes.length,
                questionsCount: v3.quizQuestions.length,
              ),
            );
          } else {
            final legacy = envelope.legacy!;
            results.add(
              LocalRestorePointInfo(
                path: file.path,
                fileName: fileName,
                createdAt: createdAt,
                sizeBytes: stat.size,
                isValid: true,
                semestersCount: legacy.scheduleSets.length,
                slotsCount: legacy.courses.length,
              ),
            );
          }
        } catch (_) {
          results.add(
            LocalRestorePointInfo(
              path: file.path,
              fileName: fileName,
              createdAt: createdAt,
              sizeBytes: stat.size,
              isValid: false,
              errorMessage: '快照文件已损坏或格式不受支持',
            ),
          );
        }
      } catch (_) {}
    }

    results.sort((a, b) {
      final byTime = b.createdAt.compareTo(a.createdAt);
      if (byTime != 0) return byTime;
      return b.fileName.compareTo(a.fileName);
    });
    return results;
  }

  /// 从指定的本地安全恢复点回滚全量工作台数据（强校验路径边界，回滚前自动为当前状态再保存一份恢复点）。
  Future<Map<String, dynamic>> restoreFromLocalRestorePoint(
    String filePath, {
    Future<String> Function()? restorePointDirResolver,
  }) async {
    final backupDir = await _resolveRestorePointDir(
      restorePointDirResolver: restorePointDirResolver,
    );
    if (backupDir == null || !_isAllowedRestorePointFile(backupDir, filePath)) {
      throw const FormatException('无效的恢复点路径');
    }
    final file = File(filePath);
    if (!await file.exists()) {
      throw const FormatException('所选恢复点文件不存在');
    }
    final content = await file.readAsString();
    return importFromJson(
      content,
      restorePointDirResolver: restorePointDirResolver,
    );
  }

  /// 删除指定的本地安全恢复点（强校验路径位于受控 backups 目录内且文件名匹配前缀）。
  Future<bool> deleteLocalRestorePoint(
    String filePath, {
    Future<String> Function()? restorePointDirResolver,
  }) async {
    final backupDir = await _resolveRestorePointDir(
      restorePointDirResolver: restorePointDirResolver,
    );
    if (backupDir == null || !_isAllowedRestorePointFile(backupDir, filePath)) {
      throw const FormatException('无效的恢复点路径');
    }
    final file = File(filePath);
    if (!await file.exists()) return false;
    await file.delete();
    return true;
  }

  Future<Map<String, dynamic>> importFromJson(
    String jsonStr, {
    Future<String> Function()? restorePointDirResolver,
  }) async {
    try {
      final envelope = ScheduleDataValidator.parseAnyBackupJson(jsonStr);
      final db = await database;
      final ownerId = await getCurrentOwnerId();
      final now = DateTime.now().toUtc();
      final nowIso = now.toIso8601String();
      final sync = SyncMetadata.now(ownerId: ownerId, clock: now);

      if (envelope.isV3) {
        final v3 = envelope.v3!;
        final restorePointPath = await createAutoRestorePoint(
          restorePointDirResolver: restorePointDirResolver,
        );

        String? resolvedActiveSemesterId;
        await db.transaction((txn) async {
          await _softDeleteAllActiveInTxn(txn, nowIso, ownerId: ownerId);
          const uuid = Uuid();

          // DATA-02：若导入的记录 ID 在本机已归属同设备其他账号，自动重映射新 UUID，绝不跨账号劫持覆盖
          Future<String> safeImportId(String table, String rawId) async {
            if (ownerId == null || ownerId.isEmpty) return rawId;
            final rows = await txn.query(
              table,
              columns: ['owner_id'],
              where: 'id = ?',
              whereArgs: [rawId],
              limit: 1,
            );
            if (rows.isNotEmpty) {
              final existingOwner = rows.first['owner_id'] as String?;
              if (existingOwner != null &&
                  existingOwner.isNotEmpty &&
                  existingOwner != ownerId) {
                return uuid.v4();
              }
            }
            return rawId;
          }

          SyncMetadata restoredSync(SyncMetadata original) => SyncMetadata(
            ownerId: ownerId,
            createdAt: original.createdAt,
            updatedAt: now,
            deletedAt: null,
            syncStatus: SyncStatus.dirty,
          );

          final semIdMap = <String, String>{};
          final subjIdMap = <String, String>{};
          final questionIdMap = <String, String>{};

          final semestersWithSlots = v3.semesterTimeSlots
              .map((t) => t.semesterId)
              .toSet();

          for (final sem in v3.semesters) {
            final targetSemId = await safeImportId('semesters', sem.id);
            semIdMap[sem.id] = targetSemId;
            await WorkspaceDatabaseSchema.upsertRowSafe(
              txn,
              'semesters',
              sem
                  .copyWith(id: targetSemId, sync: restoredSync(sem.sync))
                  .toMap(),
            );
            if (!semestersWithSlots.contains(sem.id)) {
              for (final fallbackSlot in defaultTimeSlots) {
                await WorkspaceDatabaseSchema.upsertRowSafe(
                  txn,
                  'semester_time_slots',
                  SemesterTimeSlot(
                    id: uuid.v4(),
                    semesterId: targetSemId,
                    period: fallbackSlot.period,
                    startTime: fallbackSlot.startTime,
                    endTime: fallbackSlot.endTime,
                    sync: sync,
                  ).toMap(),
                );
              }
            }
          }

          for (final slot in v3.semesterTimeSlots) {
            final targetSlotId = await safeImportId(
              'semester_time_slots',
              slot.id,
            );
            final targetSemId = semIdMap[slot.semesterId] ?? slot.semesterId;
            await WorkspaceDatabaseSchema.upsertRowSafe(
              txn,
              'semester_time_slots',
              SemesterTimeSlot(
                id: targetSlotId,
                semesterId: targetSemId,
                period: slot.period,
                startTime: slot.startTime,
                endTime: slot.endTime,
                sync: restoredSync(slot.sync),
              ).toMap(),
            );
          }

          for (final subj in v3.subjects) {
            final targetSubjId = await safeImportId('subjects', subj.id);
            final targetSemId = semIdMap[subj.semesterId] ?? subj.semesterId;
            subjIdMap[subj.id] = targetSubjId;
            await WorkspaceDatabaseSchema.upsertRowSafe(
              txn,
              'subjects',
              subj
                  .copyWith(
                    id: targetSubjId,
                    semesterId: targetSemId,
                    sync: restoredSync(subj.sync),
                  )
                  .toMap(),
            );
          }

          for (final slot in v3.scheduleSlots) {
            final targetSlotId = await safeImportId('schedule_slots', slot.id);
            final targetSubjId = subjIdMap[slot.subjectId] ?? slot.subjectId;
            await WorkspaceDatabaseSchema.upsertRowSafe(
              txn,
              'schedule_slots',
              slot
                  .copyWith(
                    id: targetSlotId,
                    subjectId: targetSubjId,
                    sync: restoredSync(slot.sync),
                  )
                  .toMap(),
            );
          }

          for (final task in v3.taskEvents) {
            final targetTaskId = await safeImportId('task_events', task.id);
            final targetSemId = semIdMap[task.semesterId] ?? task.semesterId;
            final targetSubjId = task.subjectId == null
                ? null
                : (subjIdMap[task.subjectId!] ?? task.subjectId);
            await WorkspaceDatabaseSchema.upsertRowSafe(
              txn,
              'task_events',
              task
                  .copyWith(
                    id: targetTaskId,
                    semesterId: targetSemId,
                    subjectId: targetSubjId,
                    clearSubject: targetSubjId == null,
                    sync: restoredSync(task.sync),
                  )
                  .toMap(),
            );
          }

          for (final note in v3.courseNotes) {
            final targetNoteId = await safeImportId('course_notes', note.id);
            final targetSubjId = subjIdMap[note.subjectId] ?? note.subjectId;
            await WorkspaceDatabaseSchema.upsertRowSafe(
              txn,
              'course_notes',
              note
                  .copyWith(
                    id: targetNoteId,
                    subjectId: targetSubjId,
                    sync: restoredSync(note.sync),
                  )
                  .toMap(),
            );
          }

          for (final q in v3.quizQuestions) {
            final targetQId = await safeImportId('quiz_questions', q.id);
            final targetSubjId = subjIdMap[q.subjectId] ?? q.subjectId;
            questionIdMap[q.id] = targetQId;
            await WorkspaceDatabaseSchema.upsertRowSafe(
              txn,
              'quiz_questions',
              q
                  .copyWith(
                    id: targetQId,
                    subjectId: targetSubjId,
                    sync: restoredSync(q.sync),
                  )
                  .toMap(),
            );
          }

          for (final a in v3.quizAttempts) {
            final targetAId = await safeImportId('quiz_attempts', a.id);
            final targetQId = questionIdMap[a.questionId] ?? a.questionId;
            await WorkspaceDatabaseSchema.upsertRowSafe(
              txn,
              'quiz_attempts',
              QuizAttempt(
                id: targetAId,
                questionId: targetQId,
                isWrong: a.isWrong,
                wrongCount: a.wrongCount,
                correctCount: a.correctCount,
                lastReviewedAt: a.lastReviewedAt,
                sync: restoredSync(a.sync),
              ).toMap(),
            );
          }
          final rawActive = v3.activeSemesterId ?? v3.semesters.first.id;
          resolvedActiveSemesterId = semIdMap[rawActive] ?? rawActive;
        });

        return {
          'version': v3.version,
          'isV3': true,
          'setsCount': v3.semesters.length,
          'semestersCount': v3.semesters.length,
          'subjectsCount': v3.subjects.length,
          'coursesCount': v3.scheduleSlots.length,
          'timeSlotsCount': v3.semesterTimeSlots.length,
          'tasksCount': v3.taskEvents.length,
          'notesCount': v3.courseNotes.length,
          'quizzesCount': v3.quizQuestions.length,
          'attemptsCount': v3.quizAttempts.length,
          'activeSemesterId': resolvedActiveSemesterId,
          'restorePointPath': restorePointPath,
        };
      }

      // 向下兼容 v1.0 / v2.0 历史仅课表备份（覆盖前同样自动生成 v3 安全恢复点）
      final imported = envelope.legacy!;
      if (imported.timeSlots.isEmpty) {
        final existingSlots = await getTimeSlots();
        ScheduleDataValidator.ensureCoursesFitTimeSlots(
          imported.courses,
          existingSlots,
        );
      }

      final slotsToWrite = imported.timeSlots.isNotEmpty
          ? imported.timeSlots
          : await getTimeSlots();
      final restorePointPath = await createAutoRestorePoint(
        restorePointDirResolver: restorePointDirResolver,
      );

      await db.transaction((txn) async {
        await _softDeleteAllActiveInTxn(txn, nowIso, ownerId: ownerId);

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
                      maxWeeks: s.maxWeeks,
                      sortOrder: s.sortOrder,
                      sync: sync,
                    ),
                  )
                  .toList();

        for (final sem in targetSemesters) {
          await WorkspaceDatabaseSchema.upsertRowSafe(
            txn,
            'semesters',
            sem.toMap(),
          );
          for (final slot in slotsToWrite) {
            await WorkspaceDatabaseSchema.upsertRowSafe(
              txn,
              'semester_time_slots',
              SemesterTimeSlot(
                id: const Uuid().v4(),
                semesterId: sem.id,
                period: slot.period,
                startTime: slot.startTime,
                endTime: slot.endTime,
                sync: sync,
              ).toMap(),
            );
          }
        }

        final fallbackSemesterId = targetSemesters.first.id;
        for (final course in imported.courses) {
          final semId = course.scheduleSetId.isEmpty
              ? fallbackSemesterId
              : course.scheduleSetId;
          final subject = await _findOrCreateSubjectInTxn(
            txn,
            semesterId: semId,
            course: course,
            sync: sync,
            ownerId: ownerId,
          );
          await WorkspaceDatabaseSchema.upsertRowSafe(
            txn,
            'schedule_slots',
            ScheduleSlot(
              id: course.id,
              subjectId: subject.id,
              day: course.day,
              startPeriod: course.startPeriod,
              duration: course.duration,
              room: course.room,
              activeWeeks: course.activeWeeks,
              reminderMinutesBefore: course.reminderMinutesBefore,
              sync: sync,
            ).toMap(),
          );
        }
      });

      return {
        'version': imported.version,
        'isV3': false,
        'setsCount': imported.isLegacy ? 1 : imported.scheduleSets.length,
        'semestersCount': imported.isLegacy ? 1 : imported.scheduleSets.length,
        'coursesCount': imported.courses.length,
        'timeSlotsCount': imported.timeSlots.length,
        'tasksCount': 0,
        'notesCount': 0,
        'quizzesCount': 0,
        'attemptsCount': 0,
        'activeSemesterId': imported.isLegacy
            ? defaultSetId
            : imported.scheduleSets.first.id,
        'restorePointPath': restorePointPath,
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

  /// 按子表 → 父表顺序软删除当前账号作用域内的全部未删除记录（单调时间戳，DATA-06）。
  Future<void> _softDeleteAllActiveInTxn(
    Transaction txn,
    String nowIso, {
    String? ownerId,
  }) async {
    final clock = DateTime.tryParse(nowIso)?.toUtc();
    final where = 'deleted_at IS NULL${_ownerFilterSql(ownerId)}';
    final whereArgs = ownerId == null ? const <Object?>[] : <Object?>[ownerId];
    for (final table in WorkspaceDatabaseSchema.syncableTables.reversed) {
      await _softDeleteRowsMonotonic(
        txn,
        table,
        where: where,
        whereArgs: whereArgs,
        clock: clock,
      );
    }
  }

  // ============ 全局 AI 跨模块原子事务写入与一键撤销 ============

  Future<AiCommitResult> applyAiActionPlan(
    AiActionPlan plan, {
    String? ownerId,
    DateTime? clock,
  }) async {
    final db = await database;
    final resolvedOwnerId = ownerId ?? await getCurrentOwnerId();
    var nowUtc = (clock ?? DateTime.now()).toUtc();
    var committedAtIso = nowUtc.toIso8601String();
    var sync = SyncMetadata.now(ownerId: resolvedOwnerId, clock: nowUtc);
    const uuid = Uuid();

    String? createdSemesterId;
    final createdSubjectIds = <String>[];
    final createdSlotIds = <String>[];
    final createdTaskIds = <String>[];
    final createdNoteIds = <String>[];
    final createdQuestionIds = <String>[];
    final previousSubjectById = <String, Map<String, dynamic>>{};
    final previousSlotById = <String, Map<String, dynamic>>{};

    var appliedSubjects = 0;
    var appliedSlots = 0;
    var appliedTasks = 0;
    var appliedNotes = 0;
    var appliedQuizzes = 0;
    String? primarySubjectId;

    await db.transaction((txn) async {
      // DATA-06 + DATA-11：预扫描本次会修改的存量科目/排课槽位，确保统一的 commit 时间戳严格晚于其既有 updated_at/server_updated_at，
      // 既保证慢时钟单调递增，又让所有写入行共享完全一致的 committedAtIso 供一键撤销校验。
      Future<void> bumpCommitClockAbove(String table, Iterable<String> ids) async {
        final unique = ids.where((e) => e.isNotEmpty).toSet().toList();
        if (unique.isEmpty) return;
        final placeholders = List.filled(unique.length, '?').join(',');
        final rows = await txn.query(
          table,
          columns: ['updated_at', 'server_updated_at'],
          where: 'id IN ($placeholders)',
          whereArgs: unique,
        );
        for (final r in rows) {
          for (final col in const ['updated_at', 'server_updated_at']) {
            final ts = DateTime.tryParse(r[col] as String? ?? '')?.toUtc();
            if (ts != null && !nowUtc.isAfter(ts)) {
              nowUtc = ts.add(const Duration(milliseconds: 1));
            }
          }
        }
      }

      final existingSubjectIds = plan.subjects
          .where((s) => s.selected && s.isValid && !s.isNew)
          .map((s) => s.subjectId)
          .where((e) => e.isNotEmpty)
          .toSet()
          .toList();
      if (existingSubjectIds.isNotEmpty) {
        await bumpCommitClockAbove('subjects', existingSubjectIds);
      }
      final splitSlotIds = plan.scheduleSlots
          .where(
            (s) =>
                s.selected &&
                s.isValid &&
                s.splitOriginalSlotId != null &&
                s.splitOriginalSlotId!.isNotEmpty,
          )
          .map((s) => s.splitOriginalSlotId!)
          .toSet()
          .toList();
      if (splitSlotIds.isNotEmpty) {
        await bumpCommitClockAbove('schedule_slots', splitSlotIds);
      }
      committedAtIso = nowUtc.toIso8601String();
      sync = SyncMetadata.now(ownerId: resolvedOwnerId, clock: nowUtc);

      var targetSemesterId = plan.activeSemesterId;
      final isCreatingNewSemester =
          plan.targetSemesterMode == AiTargetSemesterMode.createNewSemester;

      // 1. 如用户选择新建课表集，先在事务内建新学期并复制当前作息时间表
      if (isCreatingNewSemester) {
        final existingSemRows = await txn.query(
          'semesters',
          columns: ['sort_order'],
          where: 'deleted_at IS NULL',
        );
        var maxOrder = 0;
        for (final r in existingSemRows) {
          final v = (r['sort_order'] as int?) ?? 0;
          if (v > maxOrder) maxOrder = v;
        }
        final semId = uuid.v4();
        final semName = plan.newSemesterName.trim().isEmpty
            ? '${plan.activeSemesterName}（AI 导入）'
            : plan.newSemesterName.trim();
        final semester = Semester(
          id: semId,
          name: semName,
          semesterStart: normalizeSemesterStart(
            plan.newSemesterStart ?? defaultSemesterStart,
          ),
          sortOrder: maxOrder + 1,
          sync: sync,
        );
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'semesters',
          semester.toMap(),
        );

        final sourceSlots = await txn.query(
          'semester_time_slots',
          where: 'semester_id = ? AND deleted_at IS NULL',
          whereArgs: [plan.activeSemesterId],
          orderBy: 'period ASC',
        );
        if (sourceSlots.isNotEmpty) {
          for (final rawSlot in sourceSlots) {
            final slot = SemesterTimeSlot.fromMap(rawSlot);
            await WorkspaceDatabaseSchema.upsertRowSafe(
              txn,
              'semester_time_slots',
              SemesterTimeSlot(
                id: uuid.v4(),
                semesterId: semId,
                period: slot.period,
                startTime: slot.startTime,
                endTime: slot.endTime,
                sync: sync,
              ).toMap(),
            );
          }
        } else {
          for (final slot in defaultTimeSlots) {
            await WorkspaceDatabaseSchema.upsertRowSafe(
              txn,
              'semester_time_slots',
              SemesterTimeSlot(
                id: uuid.v4(),
                semesterId: semId,
                period: slot.period,
                startTime: slot.startTime,
                endTime: slot.endTime,
                sync: sync,
              ).toMap(),
            );
          }
        }
        targetSemesterId = semId;
        createdSemesterId = semId;
      }

      // 维护本次事务内 resolutionKey -> 真实已落库 subjectId 的映射，保证外键完整性
      final ensuredSubjectIdByKey = <String, String>{};
      final resolutionByKey = {
        for (final r in plan.subjectResolutions) r.key: r,
      };
      final stagedSubjectByKey = {
        for (final s in plan.subjects) s.resolutionKey: s,
      };

      Future<String> ensureSubjectInTxn(String resolutionKey) async {
        final cached = ensuredSubjectIdByKey[resolutionKey];
        if (cached != null) return cached;

        final staged = stagedSubjectByKey[resolutionKey];
        final res = resolutionByKey[resolutionKey];

        if (!isCreatingNewSemester && res != null && !res.createNew) {
          final existingRows = await txn.query(
            'subjects',
            where: 'id = ? AND deleted_at IS NULL',
            whereArgs: [res.assignedSubjectId],
            limit: 1,
          );
          if (existingRows.isNotEmpty) {
            ensuredSubjectIdByKey[resolutionKey] = res.assignedSubjectId;
            return res.assignedSubjectId;
          }
        }

        final nextId = isCreatingNewSemester
            ? uuid.v4()
            : (staged?.subjectId ?? res?.assignedSubjectId ?? uuid.v4());
        final subj = Subject(
          id: nextId,
          semesterId: targetSemesterId,
          name: (staged?.name ?? res?.proposedName ?? '未命名课程').trim(),
          teacher: (staged?.teacher ?? res?.proposedTeacher ?? '').trim(),
          colorValue:
              staged?.colorValue ??
              res?.proposedColorValue ??
              presetColors.first,
          note: (staged?.note ?? res?.proposedNote ?? '').trim(),
          sync: sync,
        );
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'subjects',
          subj.toMap(),
        );
        createdSubjectIds.add(nextId);
        ensuredSubjectIdByKey[resolutionKey] = nextId;
        return nextId;
      }

      // 2. 应用已勾选的科目新建或备注更新
      for (final s in plan.subjects) {
        if (!s.selected || !s.isValid) continue;
        if (isCreatingNewSemester || s.isNew) {
          final id = await ensureSubjectInTxn(s.resolutionKey);
          primarySubjectId ??= id;
          appliedSubjects++;
        } else {
          final rows = await txn.query(
            'subjects',
            where: 'id = ? AND deleted_at IS NULL',
            whereArgs: [s.subjectId],
            limit: 1,
          );
          if (rows.isEmpty) {
            final id = await ensureSubjectInTxn(s.resolutionKey);
            primarySubjectId ??= id;
            appliedSubjects++;
            continue;
          }
          final current = Subject.fromMap(rows.first);
          previousSubjectById.putIfAbsent(
            current.id,
            () => Map<String, dynamic>.from(rows.first),
          );
          final mergedNote = s.note.trim().isEmpty
              ? current.note
              : (current.note.trim().isEmpty
                    ? s.note.trim()
                    : '${current.note.trim()}\n${s.note.trim()}');
          final mergedTeacher = current.teacher.trim().isEmpty &&
                  s.teacher.trim().isNotEmpty
              ? s.teacher.trim()
              : current.teacher;
          final updated = current.copyWith(
            teacher: mergedTeacher,
            note: mergedNote,
            sync: current.sync.markDirty(
              ownerId: resolvedOwnerId,
              clock: nowUtc,
              enforceMonotonic: false,
            ),
          );
          await WorkspaceDatabaseSchema.upsertRowSafe(
            txn,
            'subjects',
            updated.toMap(),
          );
          ensuredSubjectIdByKey[s.resolutionKey] = current.id;
          primarySubjectId ??= current.id;
          appliedSubjects++;
        }
      }

      // 3. 应用已勾选的排课与调课拆分（事务内按最新作息表节次重验，修复 P1-16）
      final liveMaxPeriodRow = await txn.rawQuery(
        'SELECT MAX(period) AS max_p FROM semester_time_slots '
        'WHERE semester_id = ? AND deleted_at IS NULL',
        [targetSemesterId],
      );
      final liveMaxPeriod =
          (liveMaxPeriodRow.isNotEmpty
              ? liveMaxPeriodRow.first['max_p'] as int?
              : null) ??
          defaultTimeSlots.length;

      for (final slotOp in plan.scheduleSlots) {
        if (!slotOp.selected || !slotOp.isValid) continue;
        final validWeeks = slotOp.activeWeeks
            .where((w) => w >= 1 && w <= maxAllowedSemesterWeeks)
            .toSet()
            .toList()
          ..sort();
        if (slotOp.day < 1 ||
            slotOp.day > 7 ||
            slotOp.startPeriod < 1 ||
            slotOp.duration < 1 ||
            slotOp.startPeriod + slotOp.duration - 1 > liveMaxPeriod ||
            validWeeks.isEmpty) {
          throw StateError(
            '排课「${slotOp.subjectName}」节次或周次超出当前学期允许范围（最大第 $liveMaxPeriod 节），已中止本次写入',
          );
        }
        final subjectId = await ensureSubjectInTxn(slotOp.resolutionKey);
        primarySubjectId ??= subjectId;

        if (!isCreatingNewSemester &&
            slotOp.splitOriginalSlotId != null &&
            slotOp.splitRemainingWeeks != null) {
          final origRows = await txn.query(
            'schedule_slots',
            where: 'id = ? AND deleted_at IS NULL',
            whereArgs: [slotOp.splitOriginalSlotId],
            limit: 1,
          );
          if (origRows.isNotEmpty) {
            final orig = ScheduleSlot.fromMap(origRows.first);
            previousSlotById.putIfAbsent(
              orig.id,
              () => Map<String, dynamic>.from(origRows.first),
            );
            // VER-AI-02：始终按实时原槽位减去本次迁出的 validWeeks 动态计算剩余周次，
            // 彻底杜绝预览卡片修改周次后按过期 splitRemainingWeeks 静默删课与重复课。
            final movedSet = validWeeks.toSet();
            final remainingWeeks = orig.activeWeeks
                .where((w) => !movedSet.contains(w))
                .toList()
              ..sort();
            if (remainingWeeks.isEmpty) {
              await txn.update(
                'schedule_slots',
                {
                  'deleted_at': committedAtIso,
                  'updated_at': committedAtIso,
                  'sync_status': SyncStatus.dirty.code,
                },
                where: 'id = ?',
                whereArgs: [orig.id],
              );
            } else {
              final updatedOrig = orig.copyWith(
                activeWeeks: remainingWeeks,
                sync: orig.sync.markDirty(
                  ownerId: resolvedOwnerId,
                  clock: nowUtc,
                  enforceMonotonic: false,
                ),
              );
              await WorkspaceDatabaseSchema.upsertRowSafe(
                txn,
                'schedule_slots',
                updatedOrig.toMap(),
              );
            }
          }
        }

        // DATA-18：写入已校验去重排序的 validWeeks，防止非法/越界周次落库
        final newSlot = ScheduleSlot(
          id: slotOp.slotId,
          subjectId: subjectId,
          day: slotOp.day,
          startPeriod: slotOp.startPeriod,
          duration: slotOp.duration,
          room: slotOp.room,
          activeWeeks: validWeeks,
          sync: sync,
        );
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'schedule_slots',
          newSlot.toMap(),
        );
        createdSlotIds.add(newSlot.id);
        appliedSlots++;
      }

      // 4. 应用已勾选的 DDL / 考试（事务内二次校验标题与日期边界）
      for (final taskOp in plan.taskEvents) {
        if (!taskOp.selected || !taskOp.isValid) continue;
        if (taskOp.event.title.trim().isEmpty ||
            taskOp.event.dueAt.year < 2000 ||
            taskOp.event.dueAt.year > 2100) {
          continue;
        }
        String? subjectId;
        if (taskOp.resolutionKey != null && taskOp.resolutionKey!.isNotEmpty) {
          subjectId = await ensureSubjectInTxn(taskOp.resolutionKey!);
          primarySubjectId ??= subjectId;
        }
        final event = taskOp.event.copyWith(
          semesterId: targetSemesterId,
          subjectId: subjectId,
          clearSubject: subjectId == null,
          sync: sync,
        );
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'task_events',
          event.toMap(),
        );
        createdTaskIds.add(event.id);
        appliedTasks++;
      }

      // 5. 应用已勾选的课程 Markdown 速记
      for (final noteOp in plan.courseNotes) {
        if (!noteOp.selected || !noteOp.isValid) continue;
        final subjectId = await ensureSubjectInTxn(noteOp.resolutionKey);
        primarySubjectId ??= subjectId;
        final note = noteOp.note.copyWith(
          subjectId: subjectId,
          sync: sync,
        );
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'course_notes',
          note.toMap(),
        );
        createdNoteIds.add(note.id);
        appliedNotes++;
      }

      // 6. 应用已勾选的测验题库（事务内二次校验题目与答案合法性）
      for (final quizOp in plan.quizQuestions) {
        if (!quizOp.selected || !quizOp.isValid) continue;
        if (AiTargetResolver.validateQuizQuestion(quizOp.question) != null) {
          continue;
        }
        final subjectId = await ensureSubjectInTxn(quizOp.resolutionKey);
        primarySubjectId ??= subjectId;
        final q = quizOp.question.copyWith(
          subjectId: subjectId,
          sync: sync,
        );
        await WorkspaceDatabaseSchema.upsertRowSafe(
          txn,
          'quiz_questions',
          q.toMap(),
        );
        createdQuestionIds.add(q.id);
        appliedQuizzes++;
      }
    });

    final previousSubjectRows = previousSubjectById.values.toList();
    final previousSlotRows = previousSlotById.values.toList();

    final snapshot = AiUndoSnapshot(
      summaryLabel: plan.summary,
      committedAtIso: committedAtIso,
      createdSemesterId: createdSemesterId,
      createdSubjectIds: createdSubjectIds,
      createdSlotIds: createdSlotIds,
      createdTaskIds: createdTaskIds,
      createdNoteIds: createdNoteIds,
      createdQuestionIds: createdQuestionIds,
      previousSubjectRows: previousSubjectRows,
      previousSlotRows: previousSlotRows,
      previousActiveSemesterId: plan.activeSemesterId,
    );

    final touchedScheduleTables =
        createdSemesterId != null ||
        createdSubjectIds.isNotEmpty ||
        createdSlotIds.isNotEmpty ||
        previousSubjectRows.isNotEmpty ||
        previousSlotRows.isNotEmpty;

    return AiCommitResult(
      subjectCount: appliedSubjects,
      slotCount: appliedSlots,
      taskCount: appliedTasks,
      noteCount: appliedNotes,
      quizCount: appliedQuizzes,
      undoSnapshot: snapshot,
      touchedScheduleTables: touchedScheduleTables,
      createdSemesterId: createdSemesterId,
      primarySubjectId: primarySubjectId,
    );
  }

  /// 一键撤销某次全局 AI 写入（单事务、带版本校验）：
  /// - 仅撤销 `updated_at` 仍与提交版本一致的记录，绝不覆盖用户事后手动修改或云端合并的新版本；
  /// - 撤销新建题目时同步软删除关联 `quiz_attempts`；
  /// - 还原已修改科目/排课仅原位 `UPDATE` AI 改动字段（绝不使用 `REPLACE`）。
  Future<AiUndoResult> rollbackAiUndoSnapshot(
    AiUndoSnapshot snapshot, {
    DateTime? clock,
  }) async {
    if (snapshot.isEmpty) {
      return const AiUndoResult(revertedCount: 0, skippedModifiedCount: 0);
    }
    final db = await database;
    final nowIso = (clock ?? DateTime.now()).toUtc().toIso8601String();
    final dirtyDelete = {
      'deleted_at': nowIso,
      'updated_at': nowIso,
      'sync_status': SyncStatus.dirty.code,
    };

    bool matchesCommitVersion(String table, Map<String, dynamic> row) {
      final id = row['id'] as String? ?? '';
      return AiUndoHistory.instance.matchesRowVersion(
        snapshot,
        table,
        id,
        row['updated_at'] as String?,
      );
    }

    var revertedCount = 0;
    var skippedModifiedCount = 0;
    final skippedLabels = <String>[];

    await db.transaction((txn) async {
      Future<void> revertCreatedRows({
        required String table,
        required List<String> ids,
        String? labelColumn,
        required String Function(Map<String, dynamic> row) buildSkipLabel,
        Future<bool> Function(String id)? hasBlockingChildren,
        Future<void> Function(String id)? deleteChildrenBeforeRow,
      }) async {
        for (final id in ids) {
          final rows = await txn.query(
            table,
            columns: ['id', 'updated_at', if (labelColumn != null) labelColumn],
            where: 'id = ? AND deleted_at IS NULL',
            whereArgs: [id],
            limit: 1,
          );
          if (rows.isEmpty) continue;
          final blocked =
              hasBlockingChildren != null && await hasBlockingChildren(id);
          if (!matchesCommitVersion(table, rows.first) || blocked) {
            skippedModifiedCount++;
            skippedLabels.add(buildSkipLabel(rows.first));
            continue;
          }
          if (deleteChildrenBeforeRow != null) {
            await deleteChildrenBeforeRow(id);
          }
          await _softDeleteRowsMonotonic(
            txn,
            table,
            where: 'id = ?',
            whereArgs: [id],
            clock: clock,
          );
          revertedCount++;
        }
      }

      Future<void> restoreModifiedRows({
        required String table,
        required List<Map<String, dynamic>> previousRows,
        String? labelColumn,
        required String Function(Map<String, dynamic> row) buildSkipLabel,
        required Map<String, Object?> Function(Map<String, dynamic> prev)
        buildRestoreValues,
      }) async {
        for (final row in previousRows) {
          final id = row['id'] as String?;
          if (id == null || id.isEmpty) continue;
          final currentRows = await txn.query(
            table,
            columns: ['id', 'updated_at', if (labelColumn != null) labelColumn],
            where: 'id = ?',
            whereArgs: [id],
            limit: 1,
          );
          if (currentRows.isEmpty) continue;
          if (!matchesCommitVersion(table, currentRows.first)) {
            skippedModifiedCount++;
            skippedLabels.add(buildSkipLabel(currentRows.first));
            continue;
          }
          final restoreTs = await _monotonicUtcIsoForQuery(
            txn,
            table,
            'id = ?',
            [id],
            clock: clock,
          );
          await txn.update(
            table,
            {
              ...buildRestoreValues(row),
              'updated_at': restoreTs,
              'sync_status': SyncStatus.dirty.code,
            },
            where: 'id = ?',
            whereArgs: [id],
          );
          revertedCount++;
        }
      }

      // 子表 → 父表顺序软删除新建记录（仅删除未被事后编辑的记录）
      await revertCreatedRows(
        table: 'quiz_questions',
        ids: snapshot.createdQuestionIds,
        buildSkipLabel: (_) => '题目',
        deleteChildrenBeforeRow: (id) async {
          await txn.update(
            'quiz_attempts',
            dirtyDelete,
            where: 'question_id = ? AND deleted_at IS NULL',
            whereArgs: [id],
          );
        },
      );

      await revertCreatedRows(
        table: 'course_notes',
        ids: snapshot.createdNoteIds,
        labelColumn: 'title',
        buildSkipLabel: (row) => '速记「${row['title'] ?? ''}」',
      );

      await revertCreatedRows(
        table: 'task_events',
        ids: snapshot.createdTaskIds,
        labelColumn: 'title',
        buildSkipLabel: (row) => '任务「${row['title'] ?? ''}」',
      );

      await revertCreatedRows(
        table: 'schedule_slots',
        ids: snapshot.createdSlotIds,
        buildSkipLabel: (_) => '排课槽位',
      );

      await revertCreatedRows(
        table: 'subjects',
        ids: snapshot.createdSubjectIds,
        labelColumn: 'name',
        buildSkipLabel: (row) => '课程「${row['name'] ?? ''}」',
        hasBlockingChildren: (id) => _subjectHasActiveChildrenInTxn(txn, id),
      );

      if (snapshot.createdSemesterId != null) {
        await revertCreatedRows(
          table: 'semesters',
          ids: [snapshot.createdSemesterId!],
          labelColumn: 'name',
          buildSkipLabel: (row) => '学期「${row['name'] ?? ''}」',
          hasBlockingChildren: (id) => _semesterHasActiveChildrenInTxn(txn, id),
          deleteChildrenBeforeRow: (semId) async {
            await txn.update(
              'semester_time_slots',
              dirtyDelete,
              where: 'semester_id = ? AND deleted_at IS NULL',
              whereArgs: [semId],
            );
          },
        );
      }

      // 原位局部还原被修改的旧科目与旧排课槽位（校验版本未被事后改动，绝不使用 REPLACE）
      await restoreModifiedRows(
        table: 'subjects',
        previousRows: snapshot.previousSubjectRows,
        labelColumn: 'name',
        buildSkipLabel: (row) => '课程「${row['name'] ?? ''}」',
        buildRestoreValues: (prev) => {
          'teacher': prev['teacher'],
          'note': prev['note'],
        },
      );

      await restoreModifiedRows(
        table: 'schedule_slots',
        previousRows: snapshot.previousSlotRows,
        buildSkipLabel: (_) => '原排课槽位',
        buildRestoreValues: (prev) => {
          'active_weeks': prev['active_weeks'],
          'deleted_at': prev['deleted_at'],
        },
      );
    });

    return AiUndoResult(
      revertedCount: revertedCount,
      skippedModifiedCount: skippedModifiedCount,
      skippedLabels: skippedLabels,
    );
  }

  Future<bool> _subjectHasActiveChildrenInTxn(
    Transaction txn,
    String subjectId,
  ) async {
    for (final table in const [
      'schedule_slots',
      'course_notes',
      'quiz_questions',
      'task_events',
    ]) {
      final count = Sqflite.firstIntValue(
        await txn.rawQuery(
          'SELECT COUNT(*) FROM $table WHERE subject_id = ? AND deleted_at IS NULL',
          [subjectId],
        ),
      );
      if ((count ?? 0) > 0) return true;
    }
    return false;
  }

  Future<bool> _semesterHasActiveChildrenInTxn(
    Transaction txn,
    String semesterId,
  ) async {
    for (final table in const ['subjects', 'task_events']) {
      final count = Sqflite.firstIntValue(
        await txn.rawQuery(
          'SELECT COUNT(*) FROM $table WHERE semester_id = ? AND deleted_at IS NULL',
          [semesterId],
        ),
      );
      if ((count ?? 0) > 0) return true;
    }
    return false;
  }

  // ============ v8 本地 AI 对话 Append-Only 账本与压缩节点 CRUD（仅存本机，按 owner_id 隔离） ============

  Future<List<AiChatConversation>> listAiConversations({
    int limit = 200,
  }) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    final ownerId = await getCurrentOwnerId();
    final rows = await db.query(
      'ai_chat_conversations',
      where: ownerId == null ? null : '(owner_id = ? OR owner_id IS NULL)',
      whereArgs: ownerId == null ? null : [ownerId],
      orderBy: 'is_pinned DESC, updated_at DESC',
      limit: limit,
    );
    return rows.map(AiChatConversation.fromMap).toList();
  }

  Future<List<AiChatConversation>> searchAiConversations(
    String query, {
    int limit = 200,
  }) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      return listAiConversations(limit: limit);
    }
    final ownerId = await getCurrentOwnerId();
    final escaped = trimmed
        .replaceAll(r'\', r'\\')
        .replaceAll('%', r'\%')
        .replaceAll('_', r'\_');
    final pattern = '%$escaped%';
    final rows = await db.rawQuery(
      '''
      SELECT c.* FROM ai_chat_conversations c
      WHERE (
        c.title LIKE ? ESCAPE '\\'
        OR c.last_message_preview LIKE ? ESCAPE '\\'
        OR EXISTS (
          SELECT 1 FROM ai_chat_messages m
          WHERE m.conversation_id = c.id
            AND m.is_archived = 0
            AND m.entry_type = 'message'
            AND m.content LIKE ? ESCAPE '\\'
        )
      )
      ${_ownerFilterSql(ownerId, alias: 'c')}
      ORDER BY c.is_pinned DESC, c.updated_at DESC
      LIMIT ?
      ''',
      [pattern, pattern, pattern, if (ownerId != null) ownerId, limit],
    );
    return rows.map(AiChatConversation.fromMap).toList();
  }

  Future<void> upsertAiConversation(AiChatConversation conversation) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    final ownerId = await getCurrentOwnerId();
    final row = conversation.toMap();
    if (ownerId != null && ownerId.isNotEmpty) {
      row['owner_id'] = ownerId;
    }
    await WorkspaceDatabaseSchema.upsertRowSafe(
      db,
      'ai_chat_conversations',
      row,
    );
  }

  Future<void> renameAiConversation(
    String conversationId,
    String newTitle,
  ) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    final ownerId = await getCurrentOwnerId();
    final cleaned = newTitle.trim().isEmpty ? '新对话' : newTitle.trim();
    await db.update(
      'ai_chat_conversations',
      {'title': cleaned},
      where: 'id = ?${_ownerFilterSql(ownerId)}',
      whereArgs: [conversationId, if (ownerId != null) ownerId],
    );
  }

  Future<void> setAiConversationPinned(
    String conversationId,
    bool isPinned,
  ) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    final ownerId = await getCurrentOwnerId();
    await db.update(
      'ai_chat_conversations',
      {'is_pinned': isPinned ? 1 : 0},
      where: 'id = ?${_ownerFilterSql(ownerId)}',
      whereArgs: [conversationId, if (ownerId != null) ownerId],
    );
  }

  Future<void> deleteAiConversation(String conversationId) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    final ownerId = await getCurrentOwnerId();
    await db.transaction((txn) async {
      final allowed = await txn.query(
        'ai_chat_conversations',
        columns: ['id'],
        where: 'id = ?${_ownerFilterSql(ownerId)}',
        whereArgs: [conversationId, if (ownerId != null) ownerId],
        limit: 1,
      );
      if (allowed.isEmpty) return;
      await txn.delete(
        'ai_chat_compactions',
        where: 'conversation_id = ?',
        whereArgs: [conversationId],
      );
      await txn.delete(
        'ai_chat_messages',
        where: 'conversation_id = ?',
        whereArgs: [conversationId],
      );
      await txn.delete(
        'ai_chat_conversations',
        where: 'id = ?',
        whereArgs: [conversationId],
      );
    });
  }

  Future<bool> aiConversationExists(String conversationId) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    final ownerId = await getCurrentOwnerId();
    final rows = await db.query(
      'ai_chat_conversations',
      columns: ['id'],
      where: 'id = ?${_ownerFilterSql(ownerId)}',
      whereArgs: [conversationId, if (ownerId != null) ownerId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// 查询会话消息，默认按 `seq ASC, created_at ASC, rowid ASC` 排序；`includeArchived = false` 时仅返回活跃消息。
  Future<List<AiChatMessage>> listAiMessages(
    String conversationId, {
    int? limit,
    bool includeArchived = false,
  }) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    if (limit != null && limit <= 0) {
      return const [];
    }
    final whereClause = includeArchived
        ? 'conversation_id = ?'
        : 'conversation_id = ? AND is_archived = 0';
    if (limit != null) {
      final rows = await db.query(
        'ai_chat_messages',
        where: whereClause,
        whereArgs: [conversationId],
        orderBy: 'seq DESC, created_at DESC, rowid DESC',
        limit: limit,
      );
      return rows.map(AiChatMessage.fromMap).toList().reversed.toList();
    }
    final rows = await db.query(
      'ai_chat_messages',
      where: whereClause,
      whereArgs: [conversationId],
      orderBy: 'seq ASC, created_at ASC, rowid ASC',
    );
    return rows.map(AiChatMessage.fromMap).toList();
  }

  /// 插入或原位更新消息；若 `message.seq <= 0`，在事务内自动分配 `COALESCE(MAX(seq), 0) + 1` 并返回持久化后的实例。
  /// 若 `message.seq > 0`（已存在记录），保留原 `seq` 不变。
  Future<AiChatMessage> upsertAiMessage(
    AiChatMessage message, {
    bool updateConversationMeta = true,
  }) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    late AiChatMessage persisted;
    await db.transaction((txn) async {
      final existing = await txn.query(
        'ai_chat_messages',
        columns: ['seq'],
        where: 'id = ?',
        whereArgs: [message.id],
        limit: 1,
      );
      final int assignedSeq;
      if (existing.isNotEmpty) {
        final existingSeq = (existing.first['seq'] as num?)?.toInt() ?? 0;
        if (existingSeq > 0) {
          assignedSeq = existingSeq;
        } else if (message.seq > 0) {
          assignedSeq = message.seq;
        } else {
          assignedSeq = await _nextAiMessageSeqInTxn(
            txn,
            message.conversationId,
          );
        }
      } else if (message.seq > 0) {
        assignedSeq = message.seq;
      } else {
        assignedSeq = await _nextAiMessageSeqInTxn(
          txn,
          message.conversationId,
        );
      }

      persisted = assignedSeq == message.seq
          ? message
          : message.copyWith(seq: assignedSeq);
      await WorkspaceDatabaseSchema.upsertRowSafe(
        txn,
        'ai_chat_messages',
        persisted.toMap(),
      );
      if (updateConversationMeta) {
        await _refreshConversationMetaInTxn(
          txn,
          persisted.conversationId,
          candidateUpdatedAt: persisted.updatedAt,
        );
      }
    });
    return persisted;
  }

  Future<int> _nextAiMessageSeqInTxn(
    Transaction txn,
    String conversationId,
  ) async {
    final rows = await txn.rawQuery(
      'SELECT COALESCE(MAX(seq), 0) + 1 AS next_seq '
      'FROM ai_chat_messages WHERE conversation_id = ?',
      [conversationId],
    );
    return (rows.first['next_seq'] as num?)?.toInt() ?? 1;
  }

  /// 专用于审阅卡片修改或写入后原位更新 `plan_json` / `commit_status` / `updated_at`，绝不改动正文与 `seq`。
  Future<void> updateAiMessagePlanState(
    String messageId, {
    AiActionPlan? plan,
    AiChatCommitStatus? commitStatus,
  }) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    await db.transaction((txn) async {
      final existing = await txn.query(
        'ai_chat_messages',
        columns: ['id'],
        where: 'id = ?',
        whereArgs: [messageId],
        limit: 1,
      );
      if (existing.isEmpty) return;

      final updates = <String, Object?>{
        'updated_at': DateTime.now().toUtc().toIso8601String(),
        if (plan != null) 'plan_json': jsonEncode(plan.toJson()),
        if (commitStatus != null) 'commit_status': commitStatus.value,
      };
      await txn.update(
        'ai_chat_messages',
        updates,
        where: 'id = ?',
        whereArgs: [messageId],
      );
    });
  }

  /// Append-Only 归档指定用户消息之后的整段本轮尾部（`seq > userSeq` 且截止到下一条未归档 `user` 消息前的所有非 `user` 记录）。
  Future<int> archiveTurnTail(
    String conversationId, {
    required int userSeq,
  }) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    return db.transaction((txn) async {
      final nextUserRows = await txn.rawQuery(
        'SELECT MIN(seq) AS next_seq FROM ai_chat_messages '
        'WHERE conversation_id = ? AND is_archived = 0 AND role = ? AND seq > ?',
        [conversationId, 'user', userSeq],
      );
      final nextUserSeq = (nextUserRows.first['next_seq'] as num?)?.toInt();
      final nowIso = DateTime.now().toUtc().toIso8601String();

      final archivedCount = nextUserSeq != null
          ? await txn.update(
              'ai_chat_messages',
              {'is_archived': 1, 'updated_at': nowIso},
              where:
                  'conversation_id = ? AND is_archived = 0 AND role != ? AND seq > ? AND seq < ?',
              whereArgs: [conversationId, 'user', userSeq, nextUserSeq],
            )
          : await txn.update(
              'ai_chat_messages',
              {'is_archived': 1, 'updated_at': nowIso},
              where:
                  'conversation_id = ? AND is_archived = 0 AND role != ? AND seq > ?',
              whereArgs: [conversationId, 'user', userSeq],
            );

      if (archivedCount > 0) {
        final convRows = await txn.query(
          'ai_chat_conversations',
          columns: ['last_usage_seq'],
          where: 'id = ?',
          whereArgs: [conversationId],
          limit: 1,
        );
        if (convRows.isNotEmpty) {
          final lastUsageSeq =
              (convRows.first['last_usage_seq'] as num?)?.toInt() ?? 0;
          if (lastUsageSeq > userSeq) {
            await txn.update(
              'ai_chat_conversations',
              {
                'last_prompt_tokens': 0,
                'last_total_tokens': 0,
                'last_usage_seq': 0,
              },
              where: 'id = ?',
              whereArgs: [conversationId],
            );
          }
        }
        await _refreshConversationMetaInTxn(txn, conversationId);
      }
      return archivedCount;
    });
  }

  /// 更新会话级上下文 token 账本字段（原位 UPDATE）。
  Future<void> updateAiConversationUsage(
    String conversationId, {
    required int lastPromptTokens,
    required int lastTotalTokens,
    required int lastUsageSeq,
    int? contextWindowLimit,
  }) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    await db.update(
      'ai_chat_conversations',
      {
        'last_prompt_tokens': lastPromptTokens,
        'last_total_tokens': lastTotalTokens,
        'last_usage_seq': lastUsageSeq,
        if (contextWindowLimit != null)
          'context_window_limit': contextWindowLimit,
      },
      where: 'id = ?',
      whereArgs: [conversationId],
    );
  }

  /// 写入新压缩节点（在事务内校验会话存在且 `compactedThroughSeq > latest_compaction_seq`，并同步更新会话 `latest_compaction_seq`）。
  Future<AiChatCompaction?> insertAiCompaction(
    AiChatCompaction compaction,
  ) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    return db.transaction((txn) async {
      final convRows = await txn.query(
        'ai_chat_conversations',
        columns: ['id', 'latest_compaction_seq'],
        where: 'id = ?',
        whereArgs: [compaction.conversationId],
        limit: 1,
      );
      if (convRows.isEmpty) return null;
      final latestSeq =
          (convRows.first['latest_compaction_seq'] as num?)?.toInt() ?? 0;
      if (compaction.compactedThroughSeq <= 0 ||
          compaction.compactedThroughSeq <= latestSeq) {
        return null;
      }

      await WorkspaceDatabaseSchema.upsertRowSafe(
        txn,
        'ai_chat_compactions',
        compaction.toMap(),
      );
      await txn.update(
        'ai_chat_conversations',
        {
          'latest_compaction_seq': compaction.compactedThroughSeq,
          'last_prompt_tokens': 0,
          'last_total_tokens': 0,
          'last_usage_seq': 0,
        },
        where: 'id = ?',
        whereArgs: [compaction.conversationId],
      );
      return compaction;
    });
  }

  Future<AiChatCompaction?> getLatestAiCompaction(String conversationId) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    final rows = await db.query(
      'ai_chat_compactions',
      where: 'conversation_id = ?',
      whereArgs: [conversationId],
      orderBy: 'compacted_through_seq DESC, created_at DESC, rowid DESC',
      limit: 1,
    );
    return rows.isEmpty ? null : AiChatCompaction.fromMap(rows.first);
  }

  Future<List<AiChatCompaction>> listAiCompactions(
    String conversationId,
  ) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    final rows = await db.query(
      'ai_chat_compactions',
      where: 'conversation_id = ?',
      whereArgs: [conversationId],
      orderBy: 'compacted_through_seq ASC, created_at ASC, rowid ASC',
    );
    return rows.map(AiChatCompaction.fromMap).toList();
  }

  Future<void> deleteAiMessage(String messageId) async {
    final db = await database;
    await WorkspaceDatabaseSchema.ensureAiChatTables(db);
    await db.transaction((txn) async {
      final rows = await txn.query(
        'ai_chat_messages',
        columns: ['conversation_id'],
        where: 'id = ?',
        whereArgs: [messageId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final convId = rows.first['conversation_id'] as String?;
      await txn.delete(
        'ai_chat_messages',
        where: 'id = ?',
        whereArgs: [messageId],
      );
      if (convId != null && convId.isNotEmpty) {
        await _refreshConversationMetaInTxn(txn, convId);
      }
    });
  }

  Future<void> _refreshConversationMetaInTxn(
    Transaction txn,
    String conversationId, {
    DateTime? candidateUpdatedAt,
  }) async {
    final convRows = await txn.query(
      'ai_chat_conversations',
      columns: ['updated_at'],
      where: 'id = ?',
      whereArgs: [conversationId],
      limit: 1,
    );
    if (convRows.isEmpty) return;

    final existingUpdated = DateTime.tryParse(
      (convRows.first['updated_at'] ?? '').toString(),
    )?.toUtc();
    final msgRows = await txn.query(
      'ai_chat_messages',
      where:
          "conversation_id = ? AND is_archived = 0 AND entry_type = 'message'",
      whereArgs: [conversationId],
      orderBy: 'seq DESC, created_at DESC, rowid DESC',
    );
    final preview = msgRows.isEmpty
        ? ''
        : _buildAiMessagePreview(AiChatMessage.fromMap(msgRows.first));

    var nextUpdated = existingUpdated ?? DateTime.now().toUtc();
    if (candidateUpdatedAt != null) {
      final candidateUtc = candidateUpdatedAt.toUtc();
      if (candidateUtc.isAfter(nextUpdated)) {
        nextUpdated = candidateUtc;
      }
    }

    await txn.update(
      'ai_chat_conversations',
      {
        'message_count': msgRows.length,
        'last_message_preview': preview,
        'updated_at': nextUpdated.toUtc().toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [conversationId],
    );
  }

  static String _buildAiMessagePreview(AiChatMessage msg) {
    final compact = msg.content.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (compact.isNotEmpty) {
      return compact.length > 120 ? '${compact.substring(0, 120)}…' : compact;
    }
    if (msg.plan != null && msg.plan!.summary.trim().isNotEmpty) {
      return msg.plan!.summary.trim();
    }
    if (msg.errorMessage != null && msg.errorMessage!.trim().isNotEmpty) {
      return msg.errorMessage!.trim();
    }
    if (msg.attachments.isNotEmpty) {
      return '[附件] ${msg.attachments.map((a) => a.name).join('、')}';
    }
    return '';
  }
}

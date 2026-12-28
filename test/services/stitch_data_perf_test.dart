import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/schedule_set.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/providers/cloud_sync_provider.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/demo_workspace_seeder.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/services/supabase_cloud_service.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<(Database, DatabaseService)> _openMemoryDb() async {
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

class _CountingDatabaseService extends DatabaseService {
  _CountingDatabaseService(super.db) : super.withDatabase();

  int collectDirtyCalls = 0;
  int countDirtyCalls = 0;
  int getSubjectsCalls = 0;
  int getSubjectStatsCalls = 0;
  bool failNextSubjectDetail = false;
  Completer<void>? pauseNextGetSubjects;
  Completer<void>? getSubjectsEntered;

  @override
  Future<SyncChangeSet> collectDirtyChanges({String? ownerId}) {
    collectDirtyCalls++;
    return super.collectDirtyChanges(ownerId: ownerId);
  }

  @override
  Future<int> countDirtyChanges({String? ownerId}) {
    countDirtyCalls++;
    return super.countDirtyChanges(ownerId: ownerId);
  }

  @override
  Future<List<Subject>> getSubjectsBySemester(String semesterId) async {
    getSubjectsCalls++;
    final entered = getSubjectsEntered;
    if (entered != null && !entered.isCompleted) {
      entered.complete();
    }
    final pause = pauseNextGetSubjects;
    if (pause != null) {
      pauseNextGetSubjects = null;
      await pause.future;
    }
    return super.getSubjectsBySemester(semesterId);
  }

  @override
  Future<Map<String, Map<String, int>>> getSubjectStatsBySemester(
    String semesterId,
  ) {
    getSubjectStatsCalls++;
    return super.getSubjectStatsBySemester(semesterId);
  }

  @override
  Future<List<ScheduleSlot>> getScheduleSlotsBySubject(String subjectId) {
    if (failNextSubjectDetail) {
      failNextSubjectDetail = false;
      return Future<List<ScheduleSlot>>.error(StateError('sqlite io error'));
    }
    return super.getScheduleSlotsBySubject(subjectId);
  }
}

class _BlockingPullSyncGateway implements RemoteSyncGateway {
  final Completer<void> pullStarted = Completer<void>();
  final Completer<void> releasePull = Completer<void>();
  final List<String> pullAuthTokens = [];
  bool failFirstPullWith401 = false;
  int pullCount = 0;

  @override
  Future<RemoteSyncPullResult> pullChanges({
    required AuthSession session,
    DateTime? since,
    Map<String, TableSyncCursor>? tableCursors,
  }) async {
    pullCount++;
    pullAuthTokens.add(session.accessToken);
    if (pullCount == 1) {
      if (!pullStarted.isCompleted) pullStarted.complete();
      await releasePull.future;
      if (failFirstPullWith401) {
        throw const CloudServerException('JWT expired', statusCode: 401);
      }
    }
    return RemoteSyncPullResult(
      tables: const {},
      serverCursor: DateTime.now().toUtc(),
      tableCursors: tableCursors ?? const {},
    );
  }

  @override
  Future<RemoteSyncPushResult> pushChanges({
    required AuthSession session,
    required SyncChangeSet changeSet,
  }) async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    return RemoteSyncPushResult(
      acksByTable: {
        for (final entry in changeSet.tables.entries)
          entry.key: [
            for (final row in entry.value)
              SyncRowAck(
                id: row['id'].toString(),
                expectedLocalUpdatedAt: row['updated_at']?.toString() ?? '',
                serverUpdatedAt: nowIso,
              ),
          ],
      },
    );
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('SQLite Schema v7 performance indexes & countDirtyChanges', () {
    test('ensurePerformanceIndexes creates hot-query & sync_status indexes on creation and onOpen without bumping version', () async {
      final (db, service) = await _openMemoryDb();
      addTearDown(db.close);

      // Simulate an existing v7 database missing the new indexes, then run onOpen.
      await db.execute('DROP INDEX IF EXISTS idx_tasks_subject_active');
      await db.execute('DROP INDEX IF EXISTS idx_tasks_semester_subject');
      await db.execute('DROP INDEX IF EXISTS idx_notes_subject_active');
      for (final table in WorkspaceDatabaseSchema.syncableTables) {
        await db.execute('DROP INDEX IF EXISTS idx_${table}_sync_status');
      }

      await service.onOpen(db);

      final versionRows = await db.rawQuery('PRAGMA user_version');
      expect(
        (versionRows.first.values.first as num?)?.toInt(),
        WorkspaceDatabaseSchema.version,
      );
      expect(WorkspaceDatabaseSchema.version, 8);

      final indexRows = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index'",
      );
      final indexNames = indexRows.map((r) => r['name'] as String).toSet();

      expect(indexNames, contains('idx_tasks_subject_active'));
      expect(indexNames, contains('idx_tasks_semester_subject'));
      expect(indexNames, contains('idx_notes_subject_active'));
      for (final table in WorkspaceDatabaseSchema.syncableTables) {
        expect(indexNames, contains('idx_${table}_sync_status'));
      }
    });

    test('countDirtyChanges matches collectDirtyChanges().totalChanges across all 8 tables and owner filters', () async {
      final (db, service) = await _openMemoryDb();
      addTearDown(db.close);

      final semId = (await service.getSemesters()).single.id;

      // Unclaimed guest data + owner A data + owner B data + synced rows + soft-deleted dirty tombstones
      await service.upsertSubject(
        Subject(
          id: 'sub-guest',
          semesterId: semId,
          name: '游客课程',
        ),
      );
      await service.upsertSubject(
        Subject(
          id: 'sub-a',
          semesterId: semId,
          name: 'A 账号课程',
          sync: SyncMetadata.now(ownerId: 'owner-a'),
        ),
      );
      await service.upsertScheduleSlot(
        ScheduleSlot(
          id: 'slot-a',
          subjectId: 'sub-a',
          day: 1,
          startPeriod: 1,
          duration: 2,
          activeWeeks: const [1, 2],
          sync: SyncMetadata.now(ownerId: 'owner-a'),
        ),
      );
      await service.upsertTaskEvent(
        TaskEvent(
          id: 'task-a',
          semesterId: semId,
          subjectId: 'sub-a',
          kind: TaskEventKind.ddl,
          title: 'A 作业',
          dueAt: DateTime.utc(2026, 12, 30),
          sync: SyncMetadata.now(ownerId: 'owner-a'),
        ),
      );
      await service.upsertCourseNote(
        CourseNote(
          id: 'note-a',
          subjectId: 'sub-a',
          title: 'A 笔记',
          markdown: 'hello',
          sync: SyncMetadata.now(ownerId: 'owner-a'),
        ),
      );
      await service.upsertQuizQuestion(
        QuizQuestion(
          id: 'q-a',
          subjectId: 'sub-a',
          chapter: 'ch1',
          kind: QuizQuestionKind.single,
          stem: '1+1=?',
          options: const {'A': '2'},
          answer: 'A',
          sync: SyncMetadata.now(ownerId: 'owner-a'),
        ),
      );
      await service.setSyncMeta('current_owner_id', 'owner-a');
      await service.recordQuizAttempt(questionId: 'q-a', correct: false);

      // Owner B rows (should be counted for null/owner-b, excluded for owner-a)
      await service.upsertSubject(
        Subject(
          id: 'sub-b',
          semesterId: semId,
          name: 'B 账号课程',
          sync: SyncMetadata.now(ownerId: 'owner-b'),
        ),
      );
      await service.upsertCourseNote(
        CourseNote(
          id: 'note-b',
          subjectId: 'sub-b',
          title: 'B 笔记',
          markdown: 'other',
          sync: SyncMetadata.now(ownerId: 'owner-b'),
        ),
      );

      // Verify exact equality for null, owner-a, and owner-b
      for (final owner in <String?>[null, 'owner-a', 'owner-b', 'owner-c']) {
        final full = await service.collectDirtyChanges(ownerId: owner);
        final count = await service.countDirtyChanges(ownerId: owner);
        expect(count, equals(full.totalChanges), reason: 'owner=$owner');
      }

      // Mark some rows synced and soft-delete another to create dirty tombstone
      await service.markRowsSynced({
        'subjects': ['sub-a'],
        'course_notes': ['note-a'],
      });
      await service.softDeleteTaskEvent('task-a');

      for (final owner in <String?>[null, 'owner-a', 'owner-b']) {
        final full = await service.collectDirtyChanges(ownerId: owner);
        final count = await service.countDirtyChanges(ownerId: owner);
        expect(count, equals(full.totalChanges), reason: 'after sync owner=$owner');
      }
    });
  });

  group('WorkspaceProvider surgical edits, anti-flicker, selection & error surfacing', () {
    test('saveNote / togglePinNote / deleteNote / saveQuizQuestion / recordQuizResult preserve other subjects caches and update counts cleanly', () async {
      final (db, _) = await _openMemoryDb();
      addTearDown(db.close);
      final countingDb = _CountingDatabaseService(db);
      final semId = (await countingDb.getSemesters()).single.id;

      await countingDb.upsertSubject(
        Subject(id: 'sub-1', semesterId: semId, name: '数据结构'),
      );
      await countingDb.upsertSubject(
        Subject(id: 'sub-2', semesterId: semId, name: '操作系统'),
      );
      await countingDb.upsertScheduleSlot(
        ScheduleSlot(
          id: 'slot-2',
          subjectId: 'sub-2',
          day: 2,
          startPeriod: 3,
          duration: 2,
          room: 'B202',
          activeWeeks: const [1, 2, 3],
        ),
      );
      await countingDb.upsertCourseNote(
        CourseNote(
          id: 'note-2',
          subjectId: 'sub-2',
          title: 'OS 既有笔记',
          markdown: '进程调度',
        ),
      );

      final ws = WorkspaceProvider(
        db: countingDb,
        onScheduleTaskReminders: (_) async {},
      );
      addTearDown(ws.dispose);

      await ws.syncSemester(semId, force: true);
      // Initial refresh must NOT hijack desktop All Subjects hub (selectedSubjectId stays null)
      expect(ws.selectedSubjectId, isNull);

      // Populate cache for sub-2 and sub-1
      await ws.loadSubjectDetail('sub-2');
      await ws.loadSubjectDetail('sub-1');
      expect(ws.slotsForSubject('sub-2').length, 1);
      expect(ws.notesForSubject('sub-2').single.title, 'OS 既有笔记');

      final subjectsCallsBefore = countingDb.getSubjectsCalls;
      final statsCallsBefore = countingDb.getSubjectStatsCalls;

      // 1. Surgical saveNote on sub-1
      final note1 = CourseNote(
        id: 'note-1',
        subjectId: 'sub-1',
        title: '红黑树笔记',
        markdown: '黑高平衡',
      );
      await ws.saveNote(note1);

      expect(countingDb.getSubjectsCalls, equals(subjectsCallsBefore));
      expect(countingDb.getSubjectStatsCalls, equals(statsCallsBefore));
      expect(ws.notesForSubject('sub-1').length, 1);
      expect(ws.semesterNotes.any((n) => n.id == 'note-1'), isTrue);
      expect(ws.findSummaryById('sub-1')!.noteCount, 1);
      // Other subject's caches remain intact!
      expect(ws.slotsForSubject('sub-2').length, 1);
      expect(ws.notesForSubject('sub-2').single.title, 'OS 既有笔记');

      // 2. Surgical togglePinNote updates both subject cache and semesterNotes order
      await ws.togglePinNote(note1);
      expect(ws.notesForSubject('sub-1').single.isPinned, isTrue);
      expect(ws.semesterNotes.first.id, 'note-1');
      expect(ws.semesterNotes.first.isPinned, isTrue);
      expect(ws.notesForSubject('sub-2').length, 1);

      // 3. Surgical saveQuizQuestion & recordQuizResult
      final q1 = QuizQuestion(
        id: 'q-1',
        subjectId: 'sub-1',
        chapter: '树',
        kind: QuizQuestionKind.single,
        stem: 'BST 中序遍历是否有序？',
        options: const {'A': '是', 'B': '否'},
        answer: 'A',
      );
      await ws.saveQuizQuestion(q1);
      expect(countingDb.getSubjectsCalls, equals(subjectsCallsBefore));
      expect(ws.questionsForSubject('sub-1').length, 1);
      expect(ws.semesterQuestions.any((q) => q.id == 'q-1'), isTrue);
      expect(ws.findSummaryById('sub-1')!.quizCount, 1);
      expect(ws.findSummaryById('sub-1')!.wrongQuizCount, 0);
      expect(ws.notesForSubject('sub-2').length, 1);

      await ws.recordQuizResult(
        subjectId: 'sub-1',
        questionId: 'q-1',
        correct: false,
      );
      expect(countingDb.getSubjectsCalls, equals(subjectsCallsBefore));
      expect(ws.questionsForSubject('sub-1', wrongOnly: true).length, 1);
      expect(ws.findSummaryById('sub-1')!.wrongQuizCount, 1);
      expect(ws.slotsForSubject('sub-2').length, 1);

      // 4. Surgical deleteNote & deleteQuizQuestion
      await ws.deleteNote('sub-1', 'note-1');
      await ws.deleteQuizQuestion('sub-1', 'q-1');
      expect(countingDb.getSubjectsCalls, equals(subjectsCallsBefore));
      expect(ws.notesForSubject('sub-1'), isEmpty);
      expect(ws.findSummaryById('sub-1')!.noteCount, 0);
      expect(ws.questionsForSubject('sub-1'), isEmpty);
      expect(ws.findSummaryById('sub-1')!.quizCount, 0);
      expect(ws.findSummaryById('sub-1')!.wrongQuizCount, 0);
      // sub-2 cache STILL intact
      expect(ws.notesForSubject('sub-2').length, 1);
    });

    test('refresh does not clear existing caches before DB resolves (zero empty-state flicker) and loadSubjectDetail exposes loadError', () async {
      final (db, _) = await _openMemoryDb();
      addTearDown(db.close);
      final countingDb = _CountingDatabaseService(db);
      final semId = (await countingDb.getSemesters()).single.id;

      await countingDb.upsertSubject(
        Subject(id: 'sub-keep', semesterId: semId, name: '高等数学'),
      );
      await countingDb.upsertCourseNote(
        CourseNote(
          id: 'note-keep',
          subjectId: 'sub-keep',
          title: '微积分公式',
          markdown: '牛顿-莱布尼茨',
        ),
      );

      final ws = WorkspaceProvider(
        db: countingDb,
        onScheduleTaskReminders: (_) async {},
      );
      addTearDown(ws.dispose);

      await ws.syncSemester(semId, force: true);
      ws.selectSubject('sub-keep');
      await ws.loadSubjectDetail('sub-keep');
      expect(ws.notesForSubject('sub-keep').length, 1);

      // Pause the next refresh mid-flight and inspect caches while ws.loading == true
      final pause = Completer<void>();
      final entered = Completer<void>();
      countingDb.pauseNextGetSubjects = pause;
      countingDb.getSubjectsEntered = entered;

      var observedEmptyDuringLoading = false;
      void listener() {
        if (ws.loading && ws.notesForSubject('sub-keep').isEmpty) {
          observedEmptyDuringLoading = true;
        }
      }

      ws.addListener(listener);
      final refreshFuture = ws.refresh();
      await entered.future;
      expect(ws.loading, isTrue);
      expect(ws.notesForSubject('sub-keep').length, 1);
      expect(observedEmptyDuringLoading, isFalse);

      pause.complete();
      await refreshFuture;
      ws.removeListener(listener);

      expect(ws.loading, isFalse);
      expect(ws.notesForSubject('sub-keep').length, 1);
      expect(ws.selectedSubjectId, 'sub-keep');

      // Error in loadSubjectDetail must expose loadError instead of swallowing silently
      countingDb.failNextSubjectDetail = true;
      await ws.loadSubjectDetail('sub-keep');
      expect(ws.loadError, isNotNull);
      expect(ws.loadError, contains('sqlite io error'));
    });
  });

  group('CloudSyncProvider non-blocking token refresh & quiet dirty count', () {
    test('ensureValidAccessToken does not block behind an active syncNow and avoids duplicate refresh on sync 401', () async {
      final (db, _) = await _openMemoryDb();
      addTearDown(db.close);
      final countingDb = _CountingDatabaseService(db);

      const url = 'https://perf.supabase.co';
      var refreshHttpCalls = 0;

      final mockHttp = MockClient((request) async {
        if (request.url.path == '/auth/v1/token' &&
            request.url.queryParameters['grant_type'] == 'refresh_token') {
          refreshHttpCalls++;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'access_token': 'fresh-jwt-$refreshHttpCalls',
                'refresh_token': 'fresh-rt-$refreshHttpCalls',
                'expires_in': 3600,
                'user': {'id': 'uid-1', 'email': 'u@edu.cn'},
              }),
            ),
            200,
          );
        }
        return http.Response('{}', 200);
      });

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'cloud_auth_session_v1',
        jsonEncode({
          'userId': 'uid-1',
          'email': 'u@edu.cn',
          'accessToken': 'initial-jwt',
          'refreshToken': 'initial-rt',
          'serverOrigin': url,
          'expiresAt': DateTime.now()
              .toUtc()
              .add(const Duration(minutes: 30))
              .toIso8601String(),
        }),
      );

      final blockingSync = _BlockingPullSyncGateway()
        ..failFirstPullWith401 = true;

      final cloud = CloudSyncProvider(
        db: countingDb,
        authGateway: SupabaseAuthGateway(
          supabaseUrl: url,
          anonKey: 'anon',
          client: mockHttp,
        ),
        syncGateway: blockingSync,
      );
      addTearDown(cloud.dispose);

      await cloud.init(supabaseUrl: url, supabaseAnonKey: 'anon');

      // 1. Start a slow syncNow() that stays blocked inside pullChanges
      final syncFuture = cloud.syncNow();
      await blockingSync.pullStarted.future;

      // 2. While syncNow holds _opQueue, interactive AI calls ensureValidAccessToken(forceRefresh: true)
      final refreshedToken = await cloud
          .ensureValidAccessToken(forceRefresh: true)
          .timeout(const Duration(seconds: 2));
      expect(refreshedToken, equals('fresh-jwt-1'));
      expect(refreshHttpCalls, equals(1));
      // Sync is still in progress!
      expect(cloud.status, CloudSyncStatus.syncing);

      // 3. Release blocked pullChanges (which fails with 401 using old initial-jwt).
      // Sync should adopt the already-refreshed fresh-jwt-1 without a second refresh call!
      blockingSync.releasePull.complete();
      await syncFuture;

      expect(cloud.status, CloudSyncStatus.synced);
      expect(refreshHttpCalls, equals(1));
      expect(
        blockingSync.pullAuthTokens,
        equals(['initial-jwt', 'fresh-jwt-1']),
      );
    });

    test('refreshPendingDirtyCount uses countDirtyChanges and suppresses redundant notifications when count is unchanged', () async {
      final (db, _) = await _openMemoryDb();
      addTearDown(db.close);
      final countingDb = _CountingDatabaseService(db);

      final cloud = CloudSyncProvider(db: countingDb);
      addTearDown(cloud.dispose);

      await cloud.init(supabaseUrl: '', supabaseAnonKey: '');
      // DATA-01：全新安装未修改的默认种子不标脏（初始待同步数为 0）
      final initialDirty = cloud.pendingDirtyCount;
      expect(initialDirty, equals(0));
      expect(countingDb.countDirtyCalls, greaterThanOrEqualTo(1));
      expect(countingDb.collectDirtyCalls, equals(0));

      var notifyCount = 0;
      cloud.addListener(() => notifyCount++);

      // Repeated refresh with unchanged dirty count must NOT notify listeners
      await cloud.refreshPendingDirtyCount();
      await cloud.refreshPendingDirtyCount();
      expect(notifyCount, equals(0));
      expect(countingDb.collectDirtyCalls, equals(0));

      // Adding a dirty row changes the count -> notifies exactly once
      final semId = (await countingDb.getSemesters()).single.id;
      await countingDb.upsertSubject(
        Subject(id: 'sub-dirty-notify', semesterId: semId, name: '新课程'),
      );
      await cloud.refreshPendingDirtyCount();
      expect(cloud.pendingDirtyCount, equals(initialDirty + 1));
      expect(notifyCount, equals(1));

      // Subsequent unchanged refresh stays quiet again
      await cloud.refreshPendingDirtyCount();
      expect(notifyCount, equals(1));
    });
  });

  group('ScheduleProvider safety restore point & ScheduleSet.maxWeeks', () {
    test('resetToDemoWorkspace creates a valid safety restore point before wiping existing user data', () async {
      final (db, service) = await _openMemoryDb();
      addTearDown(db.close);

      final tempDir = await Directory.systemTemp.createTemp(
        'stitch_demo_restore_',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final provider = ScheduleProvider(db: service);
      addTearDown(provider.dispose);
      await provider.loadData();

      // Add real user course + note before resetting to demo workspace
      await provider.addCourse(
        Course(
          id: 'user-course-1',
          name: '我的真实编译原理课',
          room: '主楼 301',
          teacher: '张教授',
          day: 1,
          startPeriod: 1,
          duration: 2,
          activeWeeks: const [1, 2, 3, 4],
          colorValue: 0xFFC6613F,
        ),
      );
      final userSubjectId =
          (await service.getSubjectsBySemester(provider.activeSetId)).single.id;
      await service.upsertCourseNote(
        CourseNote(
          id: 'user-note-1',
          subjectId: userSubjectId,
          title: 'LL(1) 文法笔记',
          markdown: '消除左递归',
        ),
      );

      final restorePointPath = await provider.resetToDemoWorkspace(
        restorePointDirResolver: () async => tempDir.path,
      );

      expect(restorePointPath, isNotNull);
      expect(await File(restorePointPath!).exists(), isTrue);
      expect(provider.activeSetId, DemoWorkspaceSeeder.activeSemesterId);

      // Restore point is listed, valid, and recovers the user's original course & note!
      final points = await provider.listLocalRestorePoints(
        restorePointDirResolver: () async => tempDir.path,
      );
      expect(points.length, 1);
      expect(points.first.isValid, isTrue);
      expect(points.first.slotsCount, 1);
      expect(points.first.notesCount, 1);

      await provider.restoreFromLocalRestorePoint(
        restorePointPath,
        restorePointDirResolver: () async => tempDir.path,
      );
      expect(
        provider.courses.any((c) => c.name == '我的真实编译原理课'),
        isTrue,
      );
      final restoredNotes = await service.getNotesBySemester(
        provider.activeSetId,
      );
      expect(restoredNotes.any((n) => n.title == 'LL(1) 文法笔记'), isTrue);
    });

    test('resetToDemoWorkspace skips creating empty restore point on pristine default workspace', () async {
      final (db, service) = await _openMemoryDb();
      addTearDown(db.close);

      final tempDir = await Directory.systemTemp.createTemp(
        'stitch_demo_empty_',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final provider = ScheduleProvider(db: service);
      addTearDown(provider.dispose);
      await provider.loadData();

      final restorePointPath = await provider.resetToDemoWorkspace(
        restorePointDirResolver: () async => tempDir.path,
      );
      expect(restorePointPath, isNull);
      expect(provider.activeSetId, DemoWorkspaceSeeder.activeSemesterId);
      final points = await provider.listLocalRestorePoints(
        restorePointDirResolver: () async => tempDir.path,
      );
      expect(points, isEmpty);
    });

    test('ScheduleSet.maxWeeks clamps, serializes backward-compatibly, and round-trips through DB & ScheduleProvider', () async {
      // Model defaults, clamping & backward-compatible deserialization
      final legacySet = ScheduleSet.fromMap({
        'id': 'legacy-1',
        'name': '旧备份学期',
        'semesterStart': '2026-09-07T00:00:00.000',
        'sortOrder': 2,
      });
      expect(legacySet.maxWeeks, maxWeekCount);

      final clampedLow = ScheduleSet(
        id: 'low',
        name: '短学期',
        semesterStart: DateTime(2026, 7, 6),
        maxWeeks: 0,
      );
      expect(clampedLow.maxWeeks, 1);

      final clampedHigh = ScheduleSet(
        id: 'high',
        name: '超长学期',
        semesterStart: DateTime(2026, 9, 7),
        maxWeeks: 99,
      );
      expect(clampedHigh.maxWeeks, maxAllowedSemesterWeeks);

      final roundTripped = ScheduleSet.fromJson(
        legacySet.copyWith(maxWeeks: 16).toJson(),
      );
      expect(roundTripped.maxWeeks, 16);

      // DB + ScheduleProvider persistence round-trip
      final (db, service) = await _openMemoryDb();
      addTearDown(db.close);

      final provider = ScheduleProvider(db: service);
      addTearDown(provider.dispose);
      await provider.loadData();
      expect(provider.maxWeeks, maxWeekCount);

      final shortSem = await provider.createSet('小学期 2026', maxWeeks: 8);
      expect(shortSem.maxWeeks, 8);
      final fetchedFromDb = await service.getScheduleSet(shortSem.id);
      expect(fetchedFromDb?.maxWeeks, 8);

      await provider.switchSet(shortSem.id);
      expect(provider.maxWeeks, 8);

      await provider.setMaxWeeks(18);
      expect(provider.maxWeeks, 18);
      expect((await service.getScheduleSet(shortSem.id))?.maxWeeks, 18);

      // Reload from DB in a fresh ScheduleProvider instance
      final reloaded = ScheduleProvider(db: service);
      addTearDown(reloaded.dispose);
      await reloaded.loadData();
      expect(reloaded.activeSetId, shortSem.id);
      expect(reloaded.maxWeeks, 18);
    });

    test('deduplicated course join queries and rollbackAiUndoSnapshot preserve full semantics', () async {
      final (db, service) = await _openMemoryDb();
      addTearDown(db.close);
      final semId = (await service.getSemesters()).single.id;

      final course = Course(
        id: 'course-join-1',
        name: '线性代数',
        room: '教一 101',
        teacher: '李老师',
        day: 3,
        startPeriod: 3,
        duration: 2,
        activeWeeks: const [1, 3, 5],
        colorValue: 0xFF6C8EAD,
        note: '带教材',
        scheduleSetId: semId,
        reminderMinutesBefore: 20,
      );
      await service.insertCourse(course);

      final byId = await service.getCourse('course-join-1');
      final bySet = await service.getCoursesBySet(semId);
      final all = await service.getCourses();

      expect(byId, isNotNull);
      expect(byId!.name, '线性代数');
      expect(byId.room, '教一 101');
      expect(byId.activeWeeks, [1, 3, 5]);
      expect(byId.reminderMinutesBefore, 20);
      expect(bySet.single.id, 'course-join-1');
      expect(all.single.id, 'course-join-1');

      // Verify deduplicated rollbackAiUndoSnapshot reverts unmodified rows & skips modified ones
      final commitTime = DateTime.utc(2026, 12, 20, 10, 0, 0);
      final commitIso = commitTime.toIso8601String();
      await db.insert('subjects', {
        'id': 'ai-sub-1',
        'semester_id': semId,
        'name': 'AI 课程',
        'teacher': '王老师',
        'color_value': 0xFFC6613F,
        'note': '',
        'created_at': commitIso,
        'updated_at': commitIso,
        'sync_status': SyncStatus.dirty.code,
      });
      await db.insert('course_notes', {
        'id': 'ai-note-keep',
        'subject_id': 'ai-sub-1',
        'title': '用户改过的笔记',
        'markdown': 'edited',
        'is_pinned': 0,
        'created_at': commitIso,
        'updated_at': DateTime.utc(2026, 12, 20, 11, 0, 0).toIso8601String(),
        'sync_status': SyncStatus.dirty.code,
      });
      await db.insert('task_events', {
        'id': 'ai-task-revert',
        'semester_id': semId,
        'subject_id': 'ai-sub-1',
        'kind': 'ddl',
        'title': 'AI 作业',
        'due_at': commitIso,
        'location': '',
        'note': '',
        'is_done': 0,
        'reminder_minutes_before': 60,
        'created_at': commitIso,
        'updated_at': commitIso,
        'sync_status': SyncStatus.dirty.code,
      });

      final undoResult = await service.rollbackAiUndoSnapshot(
        AiUndoSnapshot(
          summaryLabel: '测试撤销',
          committedAtIso: commitIso,
          createdSubjectIds: const ['ai-sub-1'],
          createdNoteIds: const ['ai-note-keep'],
          createdTaskIds: const ['ai-task-revert'],
        ),
      );

      // Task reverted; modified note skipped; subject skipped because it still has an active note
      expect(undoResult.revertedCount, 1);
      expect(undoResult.skippedModifiedCount, 2);
      expect(
        undoResult.skippedLabels,
        containsAll(['速记「用户改过的笔记」', '课程「AI 课程」']),
      );
    });
  });
}

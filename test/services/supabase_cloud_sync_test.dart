import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/providers/cloud_sync_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/supabase_cloud_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<(Database, DatabaseService)> openMemoryDb() async {
    final db = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: WorkspaceDatabaseSchema.version,
        onConfigure: DatabaseService.onConfigure,
        onCreate: DatabaseService.onCreate,
        onUpgrade: DatabaseService.onUpgrade,
      ),
    );
    return (db, DatabaseService.withDatabase(db));
  }

  group('SupabaseSyncGateway SQLite <-> Postgres row mapping', () {
    test('converts jsonb and boolean fields losslessly in both directions', () {
      final pgSlot = SupabaseSyncGateway.toPostgresRow(
        'schedule_slots',
        {
          'id': 'slot-1',
          'active_weeks': '[1,2,3]',
          'sync_status': 1,
        },
        ownerId: 'user-uuid-1',
      );
      expect(pgSlot['owner_id'], 'user-uuid-1');
      expect(pgSlot.containsKey('sync_status'), isFalse);
      expect(pgSlot['active_weeks'], [1, 2, 3]);

      final sqliteSlot = SupabaseSyncGateway.fromPostgresRow(
        'schedule_slots',
        pgSlot,
      );
      expect(sqliteSlot['active_weeks'], '[1,2,3]');

      final pgTask = SupabaseSyncGateway.toPostgresRow(
        'task_events',
        {'id': 'task-1', 'is_done': 1, 'sync_status': 1},
        ownerId: 'user-uuid-1',
      );
      expect(pgTask['is_done'], isTrue);
      final sqliteTask = SupabaseSyncGateway.fromPostgresRow(
        'task_events',
        pgTask,
      );
      expect(sqliteTask['is_done'], 1);

      final pgQuiz = SupabaseSyncGateway.toPostgresRow(
        'quiz_questions',
        {'id': 'q-1', 'options': '{"A":"1","B":"2"}', 'sync_status': 1},
        ownerId: 'user-uuid-1',
      );
      expect(pgQuiz['options'], {'A': '1', 'B': '2'});
      final sqliteQuiz = SupabaseSyncGateway.fromPostgresRow(
        'quiz_questions',
        pgQuiz,
      );
      expect(jsonDecode(sqliteQuiz['options'] as String), {'A': '1', 'B': '2'});
    });
  });

  group('CloudSyncProvider end-to-end bidirectional sync', () {
    test('signIn claims offline data, pushes topologically, pulls LWW & tombstones, refreshes expired token, and signOut preserves local data', () async {
      final (db, service) = await openMemoryDb();
      addTearDown(db.close);

      final semId = (await service.getSemesters()).single.id;
      final subject = Subject(
        id: 'subj-os',
        semesterId: semId,
        name: '操作系统',
        teacher: '王教授',
      );
      await service.upsertSubject(subject);
      await service.upsertScheduleSlot(
        ScheduleSlot(
          id: 'slot-os-1',
          subjectId: subject.id,
          day: DateTime.tuesday,
          startPeriod: 3,
          duration: 2,
          room: '信工楼 302',
          activeWeeks: const [1, 2, 3, 4],
        ),
      );
      final localNote = CourseNote(
        id: 'note-os-1',
        subjectId: subject.id,
        title: '进程与线程',
        markdown: '旧版笔记内容',
        isPinned: false,
      );
      await service.upsertCourseNote(localNote);
      final taskToDeleteRemotely = TaskEvent(
        id: 'task-os-del',
        semesterId: semId,
        subjectId: subject.id,
        kind: TaskEventKind.ddl,
        title: '将被远端软删除的作业',
        dueAt: DateTime.utc(2026, 10, 20),
      );
      await service.upsertTaskEvent(taskToDeleteRemotely);

      final pushedTablesOrder = <String>[];
      final pushedPayloads = <String, List<dynamic>>{};
      var remotePullPhase = 1;
      var refreshCalled = false;
      String? lastUsedSyncToken;

      final mockHttp = MockClient((request) async {
        final path = request.url.path;

        // GoTrue password login
        if (path == '/auth/v1/token' &&
            request.url.queryParameters['grant_type'] == 'password') {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'access_token': 'token-v1',
                'refresh_token': 'refresh-v1',
                'expires_in': 3600,
                'user': {'id': 'uid-100', 'email': 'stu@demo.edu.cn'},
              }),
            ),
            200,
          );
        }

        // GoTrue token refresh
        if (path == '/auth/v1/token' &&
            request.url.queryParameters['grant_type'] == 'refresh_token') {
          refreshCalled = true;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'access_token': 'token-v2',
                'refresh_token': 'refresh-v2',
                'expires_in': 3600,
                'user': {'id': 'uid-100', 'email': 'stu@demo.edu.cn'},
              }),
            ),
            200,
          );
        }

        // GoTrue logout
        if (path == '/auth/v1/logout') {
          return http.Response('{}', 200);
        }

        // Conditional LWW push RPC (POST /rest/v1/rpc/sync_push_batch)
        if (path == '/rest/v1/rpc/sync_push_batch' && request.method == 'POST') {
          lastUsedSyncToken = request.headers['Authorization'];
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final table = body['p_table'] as String;
          final rows = body['p_rows'] as List<dynamic>;
          pushedTablesOrder.add(table);
          pushedPayloads[table] = rows;
          final nowServer = DateTime.now().toUtc().toIso8601String();
          return http.Response.bytes(
            utf8.encode(
              jsonEncode([
                for (final r in rows)
                  {
                    'id': (r as Map<String, dynamic>)['id'],
                    'server_updated_at': nowServer,
                    'status': 'applied',
                  },
              ]),
            ),
            200,
          );
        }

        // Legacy PostgREST push fallback (POST /rest/v1/<table>)
        if (path.startsWith('/rest/v1/') && request.method == 'POST') {
          final table = path.substring('/rest/v1/'.length);
          lastUsedSyncToken = request.headers['Authorization'];
          pushedTablesOrder.add(table);
          pushedPayloads[table] = jsonDecode(request.body) as List<dynamic>;
          return http.Response('', 201);
        }

        // PostgREST pull (GET /rest/v1/<table>)
        if (path.startsWith('/rest/v1/') && request.method == 'GET') {
          final table = path.substring('/rest/v1/'.length);
          lastUsedSyncToken = request.headers['Authorization'];

          if (remotePullPhase == 2 && table == 'course_notes') {
            final newerTime = DateTime.now()
                .toUtc()
                .add(const Duration(minutes: 5))
                .toIso8601String();
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  {
                    'id': 'note-os-1',
                    'owner_id': 'uid-100',
                    'subject_id': 'subj-os',
                    'title': '进程与线程（远端新版）',
                    'markdown': '来自手机端更新的 Markdown 提纲',
                    'is_pinned': true,
                    'created_at': localNote.sync.createdAt.toIso8601String(),
                    'updated_at': newerTime,
                    'deleted_at': null,
                  },
                ]),
              ),
              200,
            );
          }

          if (remotePullPhase == 2 && table == 'task_events') {
            final newerTime = DateTime.now()
                .toUtc()
                .add(const Duration(minutes: 5))
                .toIso8601String();
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  // 远端软删除墓碑
                  {
                    'id': 'task-os-del',
                    'owner_id': 'uid-100',
                    'semester_id': semId,
                    'subject_id': 'subj-os',
                    'kind': 'ddl',
                    'title': '将被远端软删除的作业',
                    'due_at': DateTime.utc(2026, 10, 20).toIso8601String(),
                    'location': '',
                    'note': '',
                    'is_done': false,
                    'reminder_minutes_before': 60,
                    'created_at':
                        taskToDeleteRemotely.sync.createdAt.toIso8601String(),
                    'updated_at': newerTime,
                    'deleted_at': newerTime,
                  },
                  // 远端新增考试
                  {
                    'id': 'task-os-remote-new',
                    'owner_id': 'uid-100',
                    'semester_id': semId,
                    'subject_id': 'subj-os',
                    'kind': 'exam',
                    'title': '操作系统期末考试（远端下发）',
                    'due_at': DateTime.utc(2026, 12, 28, 1, 0).toIso8601String(),
                    'location': '逸夫楼 101',
                    'note': '带计算器',
                    'is_done': false,
                    'reminder_minutes_before': 120,
                    'created_at': newerTime,
                    'updated_at': newerTime,
                    'deleted_at': null,
                  },
                ]),
              ),
              200,
            );
          }

          return http.Response('[]', 200);
        }

        return http.Response('Not Found', 404);
      });

      const baseUrl = 'https://demo.supabase.co';
      const anonKey = 'anon-key-xyz';

      final provider = CloudSyncProvider(
        db: service,
        authGateway: SupabaseAuthGateway(
          supabaseUrl: baseUrl,
          anonKey: anonKey,
          client: mockHttp,
        ),
        syncGateway: SupabaseSyncGateway(
          supabaseUrl: baseUrl,
          anonKey: anonKey,
          client: mockHttp,
        ),
      );
      addTearDown(provider.dispose);

      await provider.init(supabaseUrl: baseUrl, supabaseAnonKey: anonKey);
      expect(provider.isLoggedIn, isFalse);

      // 1. 首次登录：自动认领离线数据并严格按父→子外键拓扑顺序推送
      final firstSync = await provider.signIn(
        email: 'stu@demo.edu.cn',
        password: 'password123',
      );
      expect(provider.isLoggedIn, isTrue);
      expect(provider.status, CloudSyncStatus.synced);
      expect(firstSync.pushedCount, greaterThanOrEqualTo(5));
      expect(provider.pendingDirtyCount, 0);

      // 验证拓扑序：semesters 必在 subjects 之前，subjects 必在 schedule_slots/course_notes 之前
      expect(
        pushedTablesOrder.indexOf('semesters'),
        lessThan(pushedTablesOrder.indexOf('subjects')),
      );
      expect(
        pushedTablesOrder.indexOf('subjects'),
        lessThan(pushedTablesOrder.indexOf('schedule_slots')),
      );
      expect(
        pushedTablesOrder.indexOf('subjects'),
        lessThan(pushedTablesOrder.indexOf('course_notes')),
      );

      // 验证 schedule_slots 推送的 active_weeks 已经转换为 JSON 数组且带 owner_id
      final pushedSlot =
          pushedPayloads['schedule_slots']!.first as Map<String, dynamic>;
      expect(pushedSlot['owner_id'], 'uid-100');
      expect(pushedSlot['active_weeks'], [1, 2, 3, 4]);

      // 2. 模拟本地持久化会话过期 → 重新初始化 → syncNow 触发静默续期并拉取远端增量 + 软删除墓碑
      final prefs = await SharedPreferences.getInstance();
      final expiredSession = jsonEncode({
        'userId': 'uid-100',
        'email': 'stu@demo.edu.cn',
        'accessToken': 'token-expired',
        'refreshToken': 'refresh-v1',
        'expiresAt': DateTime.now()
            .toUtc()
            .subtract(const Duration(minutes: 10))
            .toIso8601String(),
      });
      await prefs.setString('cloud_auth_session_v1', expiredSession);

      final resumedProvider = CloudSyncProvider(
        db: service,
        authGateway: SupabaseAuthGateway(
          supabaseUrl: baseUrl,
          anonKey: anonKey,
          client: mockHttp,
        ),
        syncGateway: SupabaseSyncGateway(
          supabaseUrl: baseUrl,
          anonKey: anonKey,
          client: mockHttp,
        ),
      );
      addTearDown(resumedProvider.dispose);
      await resumedProvider.init(supabaseUrl: baseUrl, supabaseAnonKey: anonKey);

      remotePullPhase = 2;
      var mergedCallbackFired = false;
      final secondSync = await resumedProvider.syncNow(
        onDataMerged: () => mergedCallbackFired = true,
      );

      expect(refreshCalled, isTrue);
      expect(lastUsedSyncToken, 'Bearer token-v2');
      expect(mergedCallbackFired, isTrue);
      expect(secondSync.pulledCount, 3);

      // 验证远端新版笔记覆盖旧版且 isPinned 转回 bool true
      final notes = await service.getNotesBySubject('subj-os');
      expect(notes.single.title, '进程与线程（远端新版）');
      expect(notes.single.isPinned, isTrue);

      // 验证远端软删除墓碑生效，且远端新增考试成功落库
      final tasks = await service.getTaskEvents(semesterId: semId);
      expect(tasks.any((t) => t.id == 'task-os-del'), isFalse);
      expect(tasks.any((t) => t.id == 'task-os-remote-new'), isTrue);

      // 3. 退出登录不删除本机离线数据
      await resumedProvider.signOut();
      expect(resumedProvider.isLoggedIn, isFalse);
      expect(resumedProvider.status, CloudSyncStatus.offlineLocal);
      final remainingSubjects = await service.getSubjectsBySemester(semId);
      expect(remainingSubjects.any((s) => s.id == 'subj-os'), isTrue);
    });
  });
}

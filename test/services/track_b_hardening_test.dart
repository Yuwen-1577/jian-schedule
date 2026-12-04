import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/providers/cloud_sync_provider.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/ai_gateway_service.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/notification_service.dart';
import 'package:simple_schedule/services/schedule_data_validator.dart';
import 'package:simple_schedule/services/secure_credential_storage.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/services/supabase_cloud_service.dart';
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

class _DelayedWorkspaceDb extends DatabaseService {
  _DelayedWorkspaceDb(super.db, {required this.delaySubjectQueryForSem})
    : super.withDatabase();

  final String delaySubjectQueryForSem;
  final Completer<void> releaseDelayedQuery = Completer<void>();
  final Completer<void> delayedQueryStarted = Completer<void>();

  @override
  Future<List<Subject>> getSubjectsBySemester(String semesterId) async {
    if (semesterId == delaySubjectQueryForSem) {
      if (!delayedQueryStarted.isCompleted) {
        delayedQueryStarted.complete();
      }
      await releaseDelayedQuery.future;
    }
    return super.getSubjectsBySemester(semesterId);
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

  group('P1-01 ~ P1-06: Cloud Sync Integrity, Keyset Pagination & Isolation', () {
    test('P1-01: pull executes before push so newer remote version is never overwritten by stale offline edit', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      final semId = (await service.getSemesters()).single.id;
      final oldTime = DateTime.utc(2026, 10, 1, 8, 0, 0);
      final newerRemoteTime = DateTime.utc(2026, 10, 1, 10, 0, 0);

      await service.upsertSubject(
        Subject(
          id: 'subj-1',
          semesterId: semId,
          name: '线性代数',
          sync: SyncMetadata.now(ownerId: 'uid-a', clock: oldTime),
        ),
      );
      await service.upsertCourseNote(
        CourseNote(
          id: 'note-conflict',
          subjectId: 'subj-1',
          title: '特征值（旧离线版）',
          markdown: 'stale offline content',
          sync: SyncMetadata.now(ownerId: 'uid-a', clock: oldTime),
        ),
      );
      // 强制设置旧时间戳以模拟离线设备上的过期编辑
      await db.update(
        'course_notes',
        {'updated_at': oldTime.toIso8601String(), 'sync_status': 1},
        where: 'id = ?',
        whereArgs: ['note-conflict'],
      );
      await service.setSyncMeta('current_owner_id', 'uid-a');

      final callLog = <String>[];
      final pushedNoteIds = <String>[];

      final client = MockClient((request) async {
        final path = request.url.path;
        if (path == '/auth/v1/token') {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'access_token': 'tok-a',
                'refresh_token': 'ref-a',
                'expires_in': 3600,
                'user': {'id': 'uid-a', 'email': 'a@test.edu'},
              }),
            ),
            200,
          );
        }
        if (request.method == 'GET' && path.startsWith('/rest/v1/')) {
          final table = path.substring('/rest/v1/'.length);
          callLog.add('GET:$table');
          if (table == 'course_notes') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  {
                    'id': 'note-conflict',
                    'owner_id': 'uid-a',
                    'subject_id': 'subj-1',
                    'title': '特征值（远端新版）',
                    'markdown': 'newer remote content',
                    'is_pinned': true,
                    'created_at': oldTime.toIso8601String(),
                    'updated_at': newerRemoteTime.toIso8601String(),
                    'deleted_at': null,
                  },
                ]),
              ),
              200,
            );
          }
          return http.Response('[]', 200);
        }
        if (request.method == 'POST' && path == '/rest/v1/rpc/sync_push_batch') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final table = body['p_table'] as String;
          final rows = body['p_rows'] as List<dynamic>;
          callLog.add('POST:$table');
          if (table == 'course_notes') {
            for (final r in rows) {
              pushedNoteIds.add((r as Map)['id'].toString());
            }
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode([
                for (final r in rows)
                  {
                    'id': (r as Map)['id'],
                    'server_updated_at': newerRemoteTime.toIso8601String(),
                    'status': 'applied',
                  },
              ]),
            ),
            200,
          );
        }
        return http.Response('[]', 200);
      });

      const url = 'https://proj-a.supabase.co';
      final provider = CloudSyncProvider(
        db: service,
        authGateway: SupabaseAuthGateway(
          supabaseUrl: url,
          anonKey: 'anon-a',
          client: client,
        ),
        syncGateway: SupabaseSyncGateway(
          supabaseUrl: url,
          anonKey: 'anon-a',
          client: client,
        ),
      );
      addTearDown(provider.dispose);
      await provider.init(supabaseUrl: url, supabaseAnonKey: 'anon-a');
      await provider.signIn(email: 'a@test.edu', password: 'pw');

      // 断言所有 GET pull 都在 POST push 之前执行
      final firstPostIdx = callLog.indexWhere((e) => e.startsWith('POST:'));
      final lastGetIdx = callLog.lastIndexWhere((e) => e.startsWith('GET:'));
      expect(firstPostIdx, greaterThan(-1));
      expect(lastGetIdx, lessThan(firstPostIdx));

      // 旧本地笔记已被远端新版覆盖，绝不会被推送去覆盖远端
      expect(pushedNoteIds, isNot(contains('note-conflict')));
      final notes = await service.getNotesBySubject('subj-1');
      expect(notes.single.title, '特征值（远端新版）');
      expect(notes.single.markdown, 'newer remote content');
    });

    test('P1-02: keyset pagination pulls all 1001 rows sharing an identical updated_at without drops', () async {
      const sameTs = '2026-10-05T12:00:00.000Z';
      final allNotes = List.generate(
        1001,
        (i) => {
          'id': 'note-${i.toString().padLeft(4, '0')}',
          'owner_id': 'uid-page',
          'subject_id': 'subj-1',
          'title': '笔记 #$i',
          'markdown': '正文 $i',
          'is_pinned': false,
          'created_at': sameTs,
          'updated_at': sameTs,
          'deleted_at': null,
        },
      );

      var notePageRequests = 0;
      final client = MockClient((request) async {
        if (request.url.path != '/rest/v1/course_notes') {
          return http.Response('[]', 200);
        }
        notePageRequests++;
        final limit = int.parse(request.url.queryParameters['limit'] ?? '500');
        final orFilter = request.url.queryParameters['or'] ?? '';
        var startIdx = 0;
        if (orFilter.isNotEmpty) {
          final idMatch = RegExp(r'id\.gt\."([^"]+)"').firstMatch(orFilter);
          if (idMatch != null) {
            final lastId = idMatch.group(1)!;
            startIdx = allNotes.indexWhere((r) => (r['id'] as String).compareTo(lastId) > 0);
            if (startIdx == -1) return http.Response('[]', 200);
          }
        }
        final slice = allNotes.skip(startIdx).take(limit).toList();
        final endIdx = startIdx + slice.length - 1;
        return http.Response.bytes(
          utf8.encode(jsonEncode(slice)),
          200,
          headers: {
            'content-range': slice.isEmpty
                ? '*/${allNotes.length}'
                : '$startIdx-$endIdx/${allNotes.length}',
          },
        );
      });

      final gateway = SupabaseSyncGateway(
        supabaseUrl: 'https://demo.supabase.co',
        anonKey: 'anon',
        client: client,
        pageSize: 500,
      );

      final result = await gateway.pullChanges(
        session: const AuthSession(
          userId: 'uid-page',
          email: 'p@test.edu',
          accessToken: 'tok',
        ),
      );

      expect(notePageRequests, 3); // 500 + 500 + 1
      expect(result.tables['course_notes']?.length, 1001);
      expect(result.tableCursors['course_notes']?.lastId, 'note-1000');
      expect(result.tableCursors['course_notes']?.updatedAtIso, sameTs);
    });

    test('P1-03 & P1-06: concurrent edit during suspended push stays dirty while unedited rows adopt server_updated_at', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      final semId = (await service.getSemesters()).single.id;
      final t1 = DateTime.utc(2026, 10, 1, 9, 0, 0);
      final serverAuthoritativeTs = DateTime.utc(2026, 10, 1, 9, 0, 5).toIso8601String();

      await service.upsertSubject(
        Subject(
          id: 'subj-race',
          semesterId: semId,
          name: '概率论',
          sync: SyncMetadata.now(ownerId: 'uid-r', clock: t1),
        ),
      );
      await service.upsertCourseNote(
        CourseNote(
          id: 'note-race',
          subjectId: 'subj-race',
          title: '并发编辑测试',
          markdown: 'v1 内容',
          sync: SyncMetadata.now(ownerId: 'uid-r', clock: t1),
        ),
      );
      await db.update(
        'course_notes',
        {'updated_at': t1.toIso8601String(), 'sync_status': 1},
        where: 'id = ?',
        whereArgs: ['note-race'],
      );
      await service.setSyncMeta('current_owner_id', 'uid-r');

      final pushStarted = Completer<void>();
      final releasePush = Completer<void>();

      final client = MockClient((request) async {
        if (request.url.path == '/auth/v1/token') {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'access_token': 'tok-r',
                'expires_in': 3600,
                'user': {'id': 'uid-r', 'email': 'r@test.edu'},
              }),
            ),
            200,
          );
        }
        if (request.method == 'GET') {
          return http.Response('[]', 200);
        }
        if (request.url.path == '/rest/v1/rpc/sync_push_batch') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final table = body['p_table'] as String;
          final rows = body['p_rows'] as List<dynamic>;
          if (table == 'course_notes') {
            if (!pushStarted.isCompleted) pushStarted.complete();
            await releasePush.future;
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode([
                for (final r in rows)
                  {
                    'id': (r as Map)['id'],
                    'server_updated_at': serverAuthoritativeTs,
                    'status': 'applied',
                  },
              ]),
            ),
            200,
          );
        }
        return http.Response('[]', 200);
      });

      const url = 'https://proj-r.supabase.co';
      final provider = CloudSyncProvider(
        db: service,
        authGateway: SupabaseAuthGateway(
          supabaseUrl: url,
          anonKey: 'anon-r',
          client: client,
        ),
        syncGateway: SupabaseSyncGateway(
          supabaseUrl: url,
          anonKey: 'anon-r',
          client: client,
        ),
      );
      addTearDown(provider.dispose);
      await provider.init(supabaseUrl: url, supabaseAnonKey: 'anon-r');

      final signInFuture = provider.signIn(email: 'r@test.edu', password: 'pw');
      await pushStarted.future;

      // 在 course_notes 推送挂起期间，用户本地产生新的 v2 编辑
      final t2 = t1.add(const Duration(seconds: 30));
      final existingNote = (await service.getNotesBySubject('subj-race')).single;
      await service.upsertCourseNote(
        existingNote.copyWith(
          markdown: 'v2 推送期间并发编辑',
          sync: existingNote.sync.markDirty(ownerId: 'uid-r', clock: t2),
        ),
      );
      await db.update(
        'course_notes',
        {'updated_at': t2.toIso8601String(), 'sync_status': 1},
        where: 'id = ?',
        whereArgs: ['note-race'],
      );

      releasePush.complete();
      await signInFuture;

      // 断言：并发修改的 note-race 仍保持 dirty（未被旧推送 ACK 吞掉），且内容为 v2
      final noteRow = (await db.query(
        'course_notes',
        where: 'id = ?',
        whereArgs: ['note-race'],
      )).single;
      expect(noteRow['sync_status'], SyncStatus.dirty.code);
      expect(noteRow['markdown'], 'v2 推送期间并发编辑');
      expect(provider.pendingDirtyCount, 1);

      // 断言：未发生并发修改的 subj-race 已被清脏并回写服务端权威 server_updated_at（P1-06）
      final subjRow = (await db.query(
        'subjects',
        where: 'id = ?',
        whereArgs: ['subj-race'],
      )).single;
      expect(subjRow['sync_status'], SyncStatus.synced.code);
      expect(subjRow['updated_at'], serverAuthoritativeTs);
    });

    test('P1-04 & P1-05: account B cannot see account A data, signOut clears owner, and endpoint switch revokes session', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      var currentLoginEmail = 'a@test.edu';
      final tokensSentToProjB = <String>[];

      final client = MockClient((request) async {
        if (request.url.host == 'proj-b.supabase.co') {
          final auth = request.headers['Authorization'];
          if (auth != null) tokensSentToProjB.add(auth);
          return http.Response('[]', 200);
        }
        if (request.url.path == '/auth/v1/token') {
          final uid = currentLoginEmail == 'a@test.edu' ? 'uid-A' : 'uid-B';
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'access_token': 'tok-$uid',
                'refresh_token': 'ref-$uid',
                'expires_in': 3600,
                'user': {'id': uid, 'email': currentLoginEmail},
              }),
            ),
            200,
          );
        }
        if (request.url.path == '/auth/v1/logout') {
          return http.Response('{}', 200);
        }
        if (request.method == 'POST' &&
            request.url.path == '/rest/v1/rpc/sync_push_batch') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final rows = body['p_rows'] as List<dynamic>;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode([
                for (final r in rows)
                  {
                    'id': (r as Map)['id'],
                    'server_updated_at': DateTime.now().toUtc().toIso8601String(),
                    'status': 'applied',
                  },
              ]),
            ),
            200,
          );
        }
        return http.Response('[]', 200);
      });

      const urlA = 'https://proj-a.supabase.co';
      final provider = CloudSyncProvider(
        db: service,
        authGateway: SupabaseAuthGateway(
          supabaseUrl: urlA,
          anonKey: 'anon-a',
          client: client,
        ),
        syncGateway: SupabaseSyncGateway(
          supabaseUrl: urlA,
          anonKey: 'anon-a',
          client: client,
        ),
      );
      addTearDown(provider.dispose);
      await provider.init(supabaseUrl: urlA, supabaseAnonKey: 'anon-a');

      // 账号 A 登录并写入私密课程与笔记
      await provider.signIn(email: 'a@test.edu', password: 'pw');
      final semA = (await service.getSemesters()).single.id;
      await service.upsertSubject(
        Subject(id: 'subj-secret-A', semesterId: semA, name: '账号A私密课程'),
      );
      await service.upsertCourseNote(
        CourseNote(
          id: 'note-secret-A',
          subjectId: 'subj-secret-A',
          title: '账号A笔记',
          markdown: '仅A可见',
        ),
      );

      // 账号 A 退出登录 -> current_owner_id 必须被清除，后续游客写入不得挂到 uid-A
      await provider.signOut();
      expect(await service.getCurrentOwnerId(), isNull);

      // 账号 B 登录 -> 必须看不到账号 A 的任何学期/课程/笔记
      currentLoginEmail = 'b@test.edu';
      await provider.signIn(email: 'b@test.edu', password: 'pw');
      expect(await service.getCurrentOwnerId(), 'uid-B');
      expect(await service.getSubject('subj-secret-A'), isNull);
      expect(await service.getNotesBySubject('subj-secret-A'), isEmpty);
      final semBList = await service.getSemesters();
      expect(semBList, isNotEmpty);
      expect(semBList.every((s) => s.id != semA), isTrue);

      // P1-05：切换 Supabase 项目到 proj-b -> 必须立即吊销会话，不得把旧 token 发往 proj-b
      provider.updateServerConfig(
        supabaseUrl: 'https://proj-b.supabase.co',
        supabaseAnonKey: 'anon-b',
      );
      expect(provider.isLoggedIn, isFalse);
      expect(provider.session, isNull);
      await expectLater(() => provider.syncNow(), throwsA(isA<CloudServerException>()));
      expect(tokensSentToProjB, isEmpty);
    });
  });

  group('P1-10 & P1-11: Loopback URI Hardening & Fail-Closed Credential Storage', () {
    test('P1-10: rejects spoofed 127.* domains and blocks local HTTP outside debug mode', () {
      for (final malicious in [
        'http://127.evil.example/v1',
        'http://127.0.0.1.nip.io/v1',
        'http://localhost.attacker.com/v1',
        'http://api.deepseek.com/v1',
      ]) {
        expect(
          () => UnifiedAiGateway.validateSecureUri(
            malicious,
            allowLocalHttp: true,
          ),
          throwsA(isA<AiGatewayException>()),
          reason: 'Must reject spoofed/non-loopback HTTP host: $malicious',
        );
      }

      // 调试模式下精确回环允许
      expect(
        UnifiedAiGateway.validateSecureUri(
          'http://127.0.0.1:8080/v1',
          allowLocalHttp: true,
        ).host,
        '127.0.0.1',
      );
      expect(
        UnifiedAiGateway.validateSecureUri(
          'http://localhost:3000/v1',
          allowLocalHttp: true,
        ).host,
        'localhost',
      );

      // 生产模式下即使本机回环 HTTP 也被拒绝
      expect(
        () => UnifiedAiGateway.validateSecureUri(
          'http://127.0.0.1:8080/v1',
          allowLocalHttp: false,
        ),
        throwsA(isA<AiGatewayException>()),
      );
      expect(
        () => UnifiedAiGateway.validateSecureUri(
          'http://localhost:3000/v1',
          allowLocalHttp: false,
        ),
        throwsA(isA<AiGatewayException>()),
      );
    });

    test('P1-11: fail-closed SecureCredentialStorage refuses plaintext fallback and purges failed legacy migration', () async {
      final prefs = await SharedPreferences.getInstance();
      final storage = SecureCredentialStorage(
        protect: (_) async => null,
        unprotect: (_) async => null,
        allowInsecurePlaintextFallback: false,
      );

      await expectLater(
        () => storage.write(prefs, 'ocrApiKey', 'sk-super-secret-value'),
        throwsA(isA<SecureStorageException>()),
      );
      expect(prefs.getString('ocrApiKey'), isNull);

      // 旧明文迁移失败时必须移除磁盘明文而不是继续保留
      await prefs.setString('ocrApiKey', 'legacy-plaintext-key');
      final readVal = await storage.read(prefs, 'ocrApiKey');
      expect(readVal, isEmpty);
      expect(prefs.getString('ocrApiKey'), isNull);
    });
  });

  group('P1-12 ~ P1-15: Task Notifications, Provider Generations & TimeSlot Shortening', () {
    test('P1-12: WorkspaceProvider reconciles task reminders on create, toggleDone, delete & semester switch', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      final sem1 = (await service.getSemesters()).single.id;
      const sem2 = 'sem-notif-2';
      await service.upsertSemester(
        Semester(
          id: sem2,
          name: '第二学期',
          semesterStart: DateTime(2027, 3, 1),
          sortOrder: 1,
        ),
      );

      final scheduledSnapshots = <List<TaskEvent>>[];
      final ws = WorkspaceProvider(
        db: service,
        onScheduleTaskReminders: (tasks) async {
          scheduledSnapshots.add(List<TaskEvent>.from(tasks));
        },
      );
      addTearDown(ws.dispose);

      await ws.syncSemester(sem1, force: true);
      expect(scheduledSnapshots.length, 1);
      expect(scheduledSnapshots.last, isEmpty);

      // 1. 手动新增 DDL -> 触发提醒调度，且能生成有效未来计划
      final futureDue = DateTime.now().add(const Duration(days: 3));
      final ddl = TaskEvent(
        id: 'ddl-manual-1',
        semesterId: sem1,
        kind: TaskEventKind.ddl,
        title: '编译原理实验报告',
        dueAt: futureDue,
        reminderMinutesBefore: 60,
      );
      await ws.saveTaskEvent(ddl);
      expect(scheduledSnapshots.length, 2);
      expect(
        buildTaskReminderPlans(
          tasks: scheduledSnapshots.last,
          now: DateTime.now(),
        ).length,
        1,
      );

      // 2. 标记完成 -> 重新调度，未来计划降为 0（取消旧提醒）
      await ws.toggleTaskDone(ddl);
      expect(scheduledSnapshots.length, 3);
      expect(
        buildTaskReminderPlans(
          tasks: scheduledSnapshots.last,
          now: DateTime.now(),
        ),
        isEmpty,
      );

      // 3. 删除任务 -> 再次重调度
      await ws.deleteTaskEvent(ddl.id);
      expect(scheduledSnapshots.length, 4);
      expect(scheduledSnapshots.last, isEmpty);

      // 4. 切换学期 -> 重调度新学期任务集合
      await ws.syncSemester(sem2, force: true);
      expect(scheduledSnapshots.length, 5);
    });

    test('P1-14: WorkspaceProvider drops stale delayed refresh from previous semester', () async {
      final (db, baseSvc) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      final semA = (await baseSvc.getSemesters()).single.id;
      const semB = 'sem-fast-B';
      await baseSvc.upsertSemester(
        Semester(
          id: semB,
          name: 'B 学期',
          semesterStart: DateTime(2027, 2, 1),
          sortOrder: 1,
        ),
      );
      await baseSvc.upsertSubject(
        Subject(id: 'subj-A', semesterId: semA, name: 'A 学期课程'),
      );
      await baseSvc.upsertSubject(
        Subject(id: 'subj-B', semesterId: semB, name: 'B 学期课程'),
      );

      final delayedDb = _DelayedWorkspaceDb(
        db,
        delaySubjectQueryForSem: semA,
      );
      final ws = WorkspaceProvider(db: delayedDb);
      addTearDown(ws.dispose);

      // 发起慢查询（A 学期）
      final slowA = ws.syncSemester(semA, force: true);
      await delayedDb.delayedQueryStarted.future;

      // 立即切换至快查询（B 学期）并完成
      await ws.syncSemester(semB, force: true);
      expect(ws.semesterId, semB);
      expect(ws.subjects.single.subject.id, 'subj-B');

      // 释放滞后的 A 学期查询 -> 必须被世代令牌丢弃，不得污染 B 学期状态
      delayedDb.releaseDelayedQuery.complete();
      await slowA;

      expect(ws.semesterId, semB);
      expect(ws.subjects.length, 1);
      expect(ws.subjects.single.subject.id, 'subj-B');
    });

    test('P1-14: CloudSyncProvider signOut during suspended token refresh prevents silent re-login', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'cloud_auth_session_v1',
        jsonEncode({
          'userId': 'uid-race-out',
          'email': 'out@test.edu',
          'accessToken': 'expired-tok',
          'refreshToken': 'ref-tok',
          'serverOrigin': 'https://race.supabase.co',
          'expiresAt': DateTime.now()
              .toUtc()
              .subtract(const Duration(minutes: 5))
              .toIso8601String(),
        }),
      );

      final refreshStarted = Completer<void>();
      final releaseRefresh = Completer<void>();
      final client = MockClient((request) async {
        if (request.url.path == '/auth/v1/token') {
          if (!refreshStarted.isCompleted) refreshStarted.complete();
          await releaseRefresh.future;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'access_token': 'zombie-refreshed-token',
                'refresh_token': 'zombie-refresh',
                'expires_in': 3600,
                'user': {'id': 'uid-race-out', 'email': 'out@test.edu'},
              }),
            ),
            200,
          );
        }
        return http.Response('{}', 200);
      });

      const url = 'https://race.supabase.co';
      final provider = CloudSyncProvider(
        db: service,
        authGateway: SupabaseAuthGateway(
          supabaseUrl: url,
          anonKey: 'anon',
          client: client,
        ),
        syncGateway: SupabaseSyncGateway(
          supabaseUrl: url,
          anonKey: 'anon',
          client: client,
        ),
      );
      addTearDown(provider.dispose);
      await provider.init(supabaseUrl: url, supabaseAnonKey: 'anon');
      expect(provider.isLoggedIn, isTrue);

      final syncFuture = provider.syncNow();
      await refreshStarted.future;

      // 在途续期期间用户点击退出登录
      await provider.signOut();
      expect(provider.isLoggedIn, isFalse);

      // 释放滞后的续期响应
      releaseRefresh.complete();
      await expectLater(syncFuture, throwsA(isA<CloudServerException>()));

      // 断言用户仍处于已退出状态，僵尸 token 未被回写
      expect(provider.isLoggedIn, isFalse);
      expect(provider.session, isNull);
      expect(prefs.getString('cloud_auth_session_v1'), isNull);
    });

    test('P1-15: ScheduleProvider blocks shortening timeSlots below existing course endPeriod and isolates semesters', () async {
      final (db, service) = await _openIsolatedMemoryDb();
      addTearDown(db.close);

      final provider = ScheduleProvider(db: service);
      addTearDown(provider.dispose);
      await provider.loadData();

      final semA = provider.activeSetId;
      await provider.addCourse(
        Course(
          id: 'course-p10',
          name: '晚间选修课',
          room: '大礼堂',
          teacher: '刘老师',
          day: 3,
          startPeriod: 9,
          duration: 2, // endPeriod = 10
          activeWeeks: const [1, 2, 3, 4],
          colorValue: 0xFF4CAF50,
          note: '',
          scheduleSetId: semA,
        ),
      );

      // 1. 尝试将 12 节缩短为 4 节 -> 必须抛出校验异常并保持 12 节不变
      final shortened = [
        TimeSlot(period: 1, startTime: '08:00', endTime: '08:45'),
        TimeSlot(period: 2, startTime: '08:55', endTime: '09:40'),
        TimeSlot(period: 3, startTime: '10:00', endTime: '10:45'),
        TimeSlot(period: 4, startTime: '10:55', endTime: '11:40'),
      ];
      await expectLater(
        () => provider.saveTimeSlots(shortened, semesterId: semA),
        throwsA(isA<ScheduleDataValidationException>()),
      );
      expect(provider.timeSlots.length, 12);

      // 2. 新建学期 B 并切换，再显式向学期 B 保存 4 节，不应影响学期 A，也不应跨学期覆盖
      final setB = await provider.createSet('学期 B');
      await provider.switchSet(setB.id);
      await provider.saveTimeSlots(shortened, semesterId: setB.id);
      expect(provider.timeSlots.length, 4);
      expect((await service.getTimeSlots(semesterId: semA)).length, 12);
    });
  });
}

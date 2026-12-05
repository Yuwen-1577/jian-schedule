import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/providers/cloud_sync_provider.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/widgets/restore_points_dialog.dart';
import 'package:simple_schedule/widgets/sync_conflicts_dialog.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<({Database raw, DatabaseService db})> _openInMemoryDb() async {
  final raw = await databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: WorkspaceDatabaseSchema.version,
      singleInstance: false,
      onConfigure: (db) async => db.execute('PRAGMA foreign_keys = ON'),
      onCreate: (db, _) async {
        await WorkspaceDatabaseSchema.createV5Tables(db);
        await WorkspaceDatabaseSchema.seedDefaultWorkspace(db);
      },
    ),
  );
  return (raw: raw, db: DatabaseService.withDatabase(raw));
}

class _FakeAuthGateway implements AuthGateway {
  _FakeAuthGateway(this._session);

  AuthSession? _session;

  @override
  AuthSession? get currentSession => _session;

  @override
  Future<AuthSession> signInWithPassword({
    required String email,
    required String password,
  }) async {
    _session = AuthSession(
      userId: 'user-w1',
      email: email,
      accessToken: 'token-w1',
    );
    return _session!;
  }

  @override
  Future<AuthSession> signUpWithPassword({
    required String email,
    required String password,
  }) => signInWithPassword(email: email, password: password);

  @override
  Future<void> signOut() async {
    _session = null;
  }
}

class _ScriptedSyncGateway implements RemoteSyncGateway {
  final List<RemoteSyncPullResult> pullQueue = [];
  final List<RemoteSyncPushResult Function(SyncChangeSet changeSet)>
  pushHandlers = [];
  final List<SyncChangeSet> pushedChangeSets = [];

  @override
  Future<RemoteSyncPullResult> pullChanges({
    required AuthSession session,
    DateTime? since,
    Map<String, TableSyncCursor>? tableCursors,
  }) async {
    if (pullQueue.isEmpty) {
      return const RemoteSyncPullResult(tables: {});
    }
    return pullQueue.removeAt(0);
  }

  @override
  Future<RemoteSyncPushResult> pushChanges({
    required AuthSession session,
    required SyncChangeSet changeSet,
  }) async {
    pushedChangeSets.add(changeSet);
    if (pushHandlers.isEmpty) {
      return const RemoteSyncPushResult(acksByTable: {});
    }
    return pushHandlers.removeAt(0)(changeSet);
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Track W1: 云同步冲突捕获、强收敛与本机快照重推', () {
    test(
      'conflict_stale 时保留本机快照、强制收敛（即使本机时钟偏快），并支持改用本机版本重推',
      () async {
        final handle = await _openInMemoryDb();
        addTearDown(() => handle.raw.close());

        final auth = _FakeAuthGateway(null);
        final syncGateway = _ScriptedSyncGateway();
        final cloud = CloudSyncProvider(
          db: handle.db,
          authGateway: auth,
          syncGateway: syncGateway,
        );
        await cloud.init(
          supabaseUrl: 'https://demo.supabase.co',
          supabaseAnonKey: 'anon-key',
        );

        // 先静默登录并清掉初始种子脏数据
        syncGateway.pullQueue.add(const RemoteSyncPullResult(tables: {}));
        syncGateway.pushHandlers.add((changeSet) {
          return RemoteSyncPushResult(
            acksByTable: {
              for (final e in changeSet.tables.entries)
                e.key: e.value
                    .map(
                      (r) => SyncRowAck(
                        id: r['id'].toString(),
                        expectedLocalUpdatedAt:
                            r['updated_at']?.toString() ?? '',
                        serverUpdatedAt: '2026-12-06T08:00:00.000Z',
                      ),
                    )
                    .toList(),
            },
          );
        });
        await cloud.signIn(email: 'w1@example.com', password: 'secret');
        expect(cloud.isLoggedIn, isTrue);

        // 写入一条本地脏课程（模拟本机时钟偏快：12:00:00Z，比服务端 11:30:00Z 更晚）
        const localSkewedIso = '2026-12-06T12:00:00.000Z';
        const serverIso = '2026-12-06T11:30:00.000Z';
        const subjectId = 'sub-conflict-1';
        await handle.raw.insert('subjects', {
          'id': subjectId,
          'semester_id': 'default',
          'name': '本机修改的线性代数',
          'teacher': '王教授',
          'color_value': 4283215696,
          'note': '本机备注',
          'owner_id': 'user-w1',
          'created_at': '2026-12-06T08:00:00.000Z',
          'updated_at': localSkewedIso,
          'deleted_at': null,
          'sync_status': SyncStatus.dirty.code,
        });

        // 第一次 pull 无变更 -> push 返回 conflict_stale -> 补拉返回云端较新版本
        syncGateway.pullQueue.add(const RemoteSyncPullResult(tables: {}));
        syncGateway.pushHandlers.add((changeSet) {
          return const RemoteSyncPushResult(
            acksByTable: {
              'subjects': [
                SyncRowAck(
                  id: subjectId,
                  expectedLocalUpdatedAt: localSkewedIso,
                  serverUpdatedAt: serverIso,
                  conflictStale: true,
                ),
              ],
            },
            conflictIdsByTable: {
              'subjects': [subjectId],
            },
          );
        });
        syncGateway.pullQueue.add(
          const RemoteSyncPullResult(
            tables: {
              'subjects': [
                {
                  'id': subjectId,
                  'semester_id': 'default',
                  'name': '云端最新线性代数',
                  'teacher': '李教授',
                  'color_value': 4283215696,
                  'note': '云端备注',
                  'owner_id': 'user-w1',
                  'created_at': '2026-12-06T08:00:00.000Z',
                  'updated_at': serverIso,
                  'deleted_at': null,
                },
              ],
            },
          ),
        );

        final summary = await cloud.syncNow();
        expect(summary.conflictCount, 1);
        expect(cloud.hasConflicts, isTrue);
        expect(cloud.recentConflicts.length, 1);

        final conflict = cloud.recentConflicts.first;
        expect(conflict.table, 'subjects');
        expect(conflict.tableLabel, '课程');
        expect(conflict.displayTitle, '本机修改的线性代数');
        expect(conflict.localSnapshot['teacher'], '王教授');
        expect(conflict.serverUpdatedAt, serverIso);

        // 验证本地即便本机时钟偏快，也已收敛到服务端版本且不再标脏
        final afterConflictRows = await handle.raw.query(
          'subjects',
          where: 'id = ?',
          whereArgs: [subjectId],
        );
        expect(afterConflictRows.single['name'], '云端最新线性代数');
        expect(afterConflictRows.single['sync_status'], SyncStatus.synced.code);

        // 用户选择「改用本机版本重推」
        syncGateway.pullQueue.add(const RemoteSyncPullResult(tables: {}));
        String? repushedName;
        String? repushedUpdatedAt;
        syncGateway.pushHandlers.add((changeSet) {
          final subRow = changeSet.tables['subjects']!.single;
          repushedName = subRow['name']?.toString();
          repushedUpdatedAt = subRow['updated_at']?.toString();
          return RemoteSyncPushResult(
            acksByTable: {
              'subjects': [
                SyncRowAck(
                  id: subjectId,
                  expectedLocalUpdatedAt: repushedUpdatedAt!,
                  serverUpdatedAt: '2026-12-06T12:05:00.000Z',
                ),
              ],
            },
          );
        });

        final resyncSummary = await cloud.keepLocalConflictAndResync(conflict);
        expect(resyncSummary, isNotNull);
        expect(resyncSummary!.pushedCount, 1);
        expect(cloud.hasConflicts, isFalse);
        expect(repushedName, '本机修改的线性代数');
        expect(
          DateTime.parse(repushedUpdatedAt!).isAfter(DateTime.parse(serverIso)),
          isTrue,
        );

        final finalRows = await handle.raw.query(
          'subjects',
          where: 'id = ?',
          whereArgs: [subjectId],
        );
        expect(finalRows.single['name'], '本机修改的线性代数');
        expect(finalRows.single['teacher'], '王教授');
        expect(finalRows.single['sync_status'], SyncStatus.synced.code);

        // 退出账号时必须清空所有冲突状态
        cloud.acknowledgeConflicts();
        await cloud.signOut();
        expect(cloud.hasConflicts, isFalse);
      },
    );
  });

  group('Track W1: 本地安全恢复点列表、回滚与路径遍历防护', () {
    test(
      '创建快照、安全跳过损坏文件、一键回滚全量工作台并拒绝越权路径',
      () async {
        final handle = await _openInMemoryDb();
        addTearDown(() => handle.raw.close());

        final tempDir = await Directory.systemTemp.createTemp('w1_restore_');
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
        Future<String> dirResolver() async => tempDir.path;

        // 写入业务数据（课程 + DDL + 笔记）
        final sub = Subject(
          id: 'sub-rp-1',
          semesterId: 'default',
          name: '操作系统',
          teacher: '陈老师',
          colorValue: 4283215696,
          note: '',
          sync: SyncMetadata.now(),
        );
        await handle.db.upsertSubject(sub);
        await handle.db.upsertTaskEvent(
          TaskEvent(
            id: 'task-rp-1',
            semesterId: 'default',
            subjectId: sub.id,
            kind: TaskEventKind.ddl,
            title: '实验二：进程调度',
            dueAt: DateTime.utc(2026, 12, 20, 12, 0),
            sync: SyncMetadata.now(),
          ),
        );
        await handle.db.upsertCourseNote(
          CourseNote(
            id: 'note-rp-1',
            subjectId: sub.id,
            title: '死锁四条件',
            markdown: '# 互斥、占有且等待、不可抢占、循环等待',
            sync: SyncMetadata.now(),
          ),
        );

        final schedule = ScheduleProvider(db: handle.db);
        addTearDown(schedule.dispose);

        final snapshotPath = await schedule.createLocalRestorePoint(
          restorePointDirResolver: dirResolver,
        );
        expect(snapshotPath, isNotNull);

        // 放入一个损坏快照文件，确认列表能安全标记而不崩溃
        final corruptFile = File(
          p.join(
            tempDir.path,
            'backups',
            'auto_restore_point_20250101_000000_000.json',
          ),
        );
        await corruptFile.writeAsString('{corrupt-json');

        final listed = await schedule.listLocalRestorePoints(
          restorePointDirResolver: dirResolver,
        );
        expect(listed.length, 2);
        final validPoint = listed.firstWhere((e) => e.path == snapshotPath);
        final corruptPoint = listed.firstWhere(
          (e) => e.path == corruptFile.path,
        );
        expect(validPoint.isValid, isTrue);
        expect(validPoint.subjectsCount, greaterThanOrEqualTo(1));
        expect(validPoint.tasksCount, 1);
        expect(validPoint.notesCount, 1);
        expect(corruptPoint.isValid, isFalse);

        // 破坏当前数据（删除任务与笔记）
        await handle.db.softDeleteTaskEvent('task-rp-1');
        await handle.db.softDeleteCourseNote('note-rp-1');
        expect((await handle.db.getTaskEvents(semesterId: 'default')).length, 0);
        expect((await handle.db.getNotesBySubject(sub.id)).length, 0);

        // 一键回滚至 snapshotPath（同时会自动为回滚前的空状态再保存一份恢复点）
        await schedule.restoreFromLocalRestorePoint(
          validPoint.path,
          restorePointDirResolver: dirResolver,
        );
        final restoredTasks = await handle.db.getTaskEvents(
          semesterId: 'default',
        );
        final restoredNotes = await handle.db.getNotesBySubject(sub.id);
        expect(restoredTasks.map((t) => t.title), contains('实验二：进程调度'));
        expect(restoredNotes.map((n) => n.title), contains('死锁四条件'));

        // 回滚前自动多生成了一份额外安全快照
        final afterRollbackList = await schedule.listLocalRestorePoints(
          restorePointDirResolver: dirResolver,
        );
        expect(afterRollbackList.length, 3);

        // 路径遍历 & 非受控文件必须被拒绝
        final outsideFile = File(p.join(tempDir.path, 'outside_secret.json'));
        await outsideFile.writeAsString('{}');
        await expectLater(
          () => schedule.deleteLocalRestorePoint(
            outsideFile.path,
            restorePointDirResolver: dirResolver,
          ),
          throwsFormatException,
        );
        await expectLater(
          () => schedule.restoreFromLocalRestorePoint(
            p.join(tempDir.path, 'backups', '..', 'outside_secret.json'),
            restorePointDirResolver: dirResolver,
          ),
          throwsFormatException,
        );
        expect(await outsideFile.exists(), isTrue);

        // 删除损坏快照成功
        final deleted = await schedule.deleteLocalRestorePoint(
          corruptFile.path,
          restorePointDirResolver: dirResolver,
        );
        expect(deleted, isTrue);
        expect(await corruptFile.exists(), isFalse);
      },
    );
  });

  group('Track W1: 冲突处理弹窗与恢复点管理弹窗响应式渲染（桌面 & 380dp 窄屏零溢出）', () {
    testWidgets('SyncConflictsDialog 在 380dp 窄屏 1.3x 字号下零溢出且支持保留云端', (
      tester,
    ) async {
      final setup = await tester.runAsync(() async {
        final handle = await _openInMemoryDb();
        final auth = _FakeAuthGateway(null);
        final syncGateway = _ScriptedSyncGateway();
        final cloud = CloudSyncProvider(
          db: handle.db,
          authGateway: auth,
          syncGateway: syncGateway,
        );
        await cloud.init(
          supabaseUrl: 'https://demo.supabase.co',
          supabaseAnonKey: 'anon-key',
        );
        syncGateway.pullQueue.add(const RemoteSyncPullResult(tables: {}));
        syncGateway.pushHandlers.add(
          (_) => const RemoteSyncPushResult(acksByTable: {}),
        );
        await cloud.signIn(email: 'ui@example.com', password: 'secret');

        await handle.raw.insert('subjects', {
          'id': 'sub-ui-1',
          'semester_id': 'default',
          'name': '超长课程标题用于验证窄屏下绝对不发生溢出折行裁剪表现',
          'teacher': '张教授',
          'color_value': 4283215696,
          'note': '',
          'owner_id': 'user-w1',
          'created_at': '2026-12-06T08:00:00.000Z',
          'updated_at': '2026-12-06T09:00:00.000Z',
          'deleted_at': null,
          'sync_status': SyncStatus.dirty.code,
        });
        syncGateway.pullQueue.add(const RemoteSyncPullResult(tables: {}));
        syncGateway.pushHandlers.add(
          (_) => const RemoteSyncPushResult(
            acksByTable: {
              'subjects': [
                SyncRowAck(
                  id: 'sub-ui-1',
                  expectedLocalUpdatedAt: '2026-12-06T09:00:00.000Z',
                  serverUpdatedAt: '2026-12-06T10:00:00.000Z',
                  conflictStale: true,
                ),
              ],
            },
            conflictIdsByTable: {
              'subjects': ['sub-ui-1'],
            },
          ),
        );
        syncGateway.pullQueue.add(const RemoteSyncPullResult(tables: {}));
        await cloud.syncNow();
        return (raw: handle.raw, cloud: cloud);
      });
      final s = setup!;
      addTearDown(s.cloud.dispose);

      await tester.binding.setSurfaceSize(const Size(380, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      try {
        await tester.pumpWidget(
          ChangeNotifierProvider<CloudSyncProvider>.value(
            value: s.cloud,
            child: MaterialApp(
              theme: buildLightTheme(Colors.indigo),
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(ctx).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: child!,
              ),
              home: const Scaffold(body: SyncConflictsDialog()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('发现 1 条同步冲突'), findsOneWidget);
        expect(find.text('保留云端'), findsOneWidget);
        expect(find.text('改用本机版本重推'), findsOneWidget);

        await tester.tap(find.text('保留云端'));
        await tester.pumpAndSettle();
        expect(find.text('所有同步冲突已解决'), findsOneWidget);
        expect(s.cloud.hasConflicts, isFalse);
      } finally {
        await tester.runAsync(s.raw.close);
      }
    });

    testWidgets('RestorePointsDialog 在 380dp 窄屏下零溢出且支持现场新建快照', (
      tester,
    ) async {
      final setup = await tester.runAsync(() async {
        final handle = await _openInMemoryDb();
        final tempDir = await Directory.systemTemp.createTemp('w1_ui_rp_');
        final schedule = ScheduleProvider(db: handle.db);
        // 预先创建 1 份快照以直接验证列表与操作栏在 380dp 窄屏 1.3x 字号下的渲染
        await schedule.createLocalRestorePoint(
          restorePointDirResolver: () async => tempDir.path,
        );
        return (raw: handle.raw, tempDir: tempDir, schedule: schedule);
      });
      final s = setup!;
      addTearDown(s.schedule.dispose);
      Future<String> dirResolver() async => s.tempDir.path;

      await tester.binding.setSurfaceSize(const Size(380, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      try {
        await tester.pumpWidget(
          ChangeNotifierProvider<ScheduleProvider>.value(
            value: s.schedule,
            child: MaterialApp(
              theme: buildLightTheme(Colors.indigo),
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(ctx).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: RestorePointsDialog(
                  restorePointDirResolver: dirResolver,
                ),
              ),
            ),
          ),
        );
        for (
          var i = 0;
          i < 10 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(find.text('本地安全恢复点'), findsOneWidget);
        expect(find.text('回滚至此快照'), findsOneWidget);
        expect(find.text('删除'), findsOneWidget);
        expect(find.text('立即创建安全快照'), findsOneWidget);

        // 也验证桌面宽屏 1280x800 渲染零溢出
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        await tester.pumpAndSettle();
        expect(find.text('回滚至此快照'), findsOneWidget);
      } finally {
        await tester.runAsync(() async {
          await s.raw.close();
          if (await s.tempDir.exists()) {
            await s.tempDir.delete(recursive: true);
          }
        });
      }
    });
  });
}

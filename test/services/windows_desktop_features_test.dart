import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/home_page.dart';
import 'package:simple_schedule/pages/workspace/note_editor_page.dart';
import 'package:simple_schedule/pages/workspace/quiz_session_page.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestScheduleProvider extends ScheduleProvider {
  _TestScheduleProvider({required this.semesterId, required List<Course> seed})
    : _seedCourses = seed;

  final String semesterId;
  final List<Course> _seedCourses;

  @override
  bool get initialized => true;

  @override
  String get activeSetId => semesterId;

  @override
  List<Course> get courses => List.unmodifiable(_seedCourses);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Windows persistent SQLite path & migration', () {
    test('stores DB under AppSupport/databases and migrates legacy DB once', () async {
      final root = await Directory.systemTemp.createTemp('simple_schedule_win_');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final legacyDir = Directory(p.join(root.path, 'legacy'))..createSync();
      final supportDir = Directory(p.join(root.path, 'appdata'))..createSync();

      Future<void> writeRealSqliteDb(String path, String marker) async {
        final db = await databaseFactoryFfi.openDatabase(path);
        await db.execute(
          'CREATE TABLE IF NOT EXISTS test_marker (val TEXT PRIMARY KEY)',
        );
        await db.delete('test_marker');
        await db.insert('test_marker', {'val': marker});
        await db.close();
      }

      Future<String?> readMarker(String path) async {
        final db = await databaseFactoryFfi.openDatabase(path);
        try {
          final rows = await db.query('test_marker', limit: 1);
          return rows.isEmpty ? null : rows.first['val'] as String?;
        } finally {
          await db.close();
        }
      }

      final legacyPath = p.join(legacyDir.path, 'schedule.db');
      await writeRealSqliteDb(legacyPath, 'legacy-sqlite-bytes');

      final resolved = await DatabaseService.resolveDatabaseFilePath(
        forceWindowsMode: true,
        appSupportDirResolver: () async => supportDir.path,
        legacyDbDirResolver: () async => legacyDir.path,
      );

      expect(resolved, p.join(supportDir.path, 'databases', 'schedule.db'));
      expect(await File(resolved).exists(), isTrue);
      expect(await readMarker(resolved), 'legacy-sqlite-bytes');

      // 再次解析时不得覆盖已有合法新库
      await writeRealSqliteDb(resolved, 'new-appdata-bytes');
      await writeRealSqliteDb(legacyPath, 'stale-legacy-bytes');
      final resolvedAgain = await DatabaseService.resolveDatabaseFilePath(
        forceWindowsMode: true,
        appSupportDirResolver: () async => supportDir.path,
        legacyDbDirResolver: () async => legacyDir.path,
      );
      expect(await readMarker(resolvedAgain), 'new-appdata-bytes');
    });
  });

  group('Windows desktop Command Palette & Keyboard Quiz', () {
    Future<(Database, DatabaseService, String, String)> createDb() async {
      final db = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: WorkspaceDatabaseSchema.version,
          onConfigure: DatabaseService.onConfigure,
          onCreate: DatabaseService.onCreate,
          onUpgrade: DatabaseService.onUpgrade,
        ),
      );
      final service = DatabaseService.withDatabase(db);
      final semId = (await service.getSemesters()).single.id;
      final subject = Subject(
        id: 'subj-net',
        semesterId: semId,
        name: '计算机网络',
        teacher: '周教授',
      );
      await service.upsertSubject(subject);
      await service.upsertCourseNote(
        CourseNote(
          id: 'note-net-1',
          subjectId: subject.id,
          title: '拥塞控制与 AIMD 速记',
          markdown: '# 慢启动与拥塞避免\n- 线性增长乘性减半',
          isPinned: true,
        ),
      );
      await service.upsertTaskEvent(
        TaskEvent(
          id: 'task-net-1',
          semesterId: semId,
          subjectId: subject.id,
          kind: TaskEventKind.ddl,
          title: 'Wireshark 实验提交',
          dueAt: DateTime(2026, 12, 10, 23, 59),
        ),
      );
      await service.insertQuizQuestions([
        QuizQuestion(
          id: 'q-net-1',
          subjectId: subject.id,
          chapter: '传输层',
          kind: QuizQuestionKind.single,
          stem: 'TCP 建立连接需要几次握手？',
          options: const {'A': '两次', 'B': '三次', 'C': '四次', 'D': '五次'},
          answer: 'B',
          explanation: 'TCP 使用三次握手同步双方初始序列号。',
        ),
      ]);
      return (db, service, semId, subject.id);
    }

    testWidgets('Command Palette opens from sidebar search and navigates to SubjectSpace', (tester) async {
      final seeded = await tester.runAsync(() async {
        final (db, service, semId, subjectId) = await createDb();
        final ws = WorkspaceProvider(db: service);
        await ws.syncSemester(semId);
        return (db, semId, subjectId, ws);
      });
      final (db, semId, _, ws) = seeded!;
      final schedule = _TestScheduleProvider(semesterId: semId, seed: const []);
      final settings = SettingsProvider();

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
              ChangeNotifierProvider<WorkspaceProvider>.value(value: ws),
              ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ],
            child: MaterialApp(
              theme: buildLightTheme(settings.seedColor),
              home: const HomePage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('搜索或跳转…'));
        await tester.pumpAndSettle();
        expect(find.text('搜索课程、DDL、考试或输入指令…'), findsOneWidget);

        await tester.enterText(find.byType(TextField), '计算机网络');
        await tester.pumpAndSettle();

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)),
        );
        await tester.pumpAndSettle();

        expect(find.text('排课概览'), findsOneWidget);
      } finally {
        tester.view.resetPhysicalSize();
        ws.dispose();
        schedule.dispose();
        settings.dispose();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.runAsync(db.close);
      }
    });

    testWidgets('QuizSessionPage accepts desktop keyboard key B to submit correct answer', (tester) async {
      final seeded = await tester.runAsync(() async {
        final (db, service, semId, subjectId) = await createDb();
        final ws = WorkspaceProvider(db: service);
        await ws.syncSemester(semId);
        await ws.loadSubjectDetail(subjectId);
        return (db, semId, subjectId, ws);
      });
      final (db, semId, subjectId, ws) = seeded!;
      final schedule = _TestScheduleProvider(semesterId: semId, seed: const []);
      final settings = SettingsProvider();

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
              ChangeNotifierProvider<WorkspaceProvider>.value(value: ws),
              ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ],
            child: MaterialApp(
              theme: buildLightTheme(settings.seedColor),
              home: QuizSessionPage(subjectId: subjectId, subjectName: '计算机网络'),
            ),
          ),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pumpAndSettle();

        expect(find.text('TCP 建立连接需要几次握手？'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pumpAndSettle();

        expect(find.text('回答正确'), findsOneWidget);
      } finally {
        tester.view.resetPhysicalSize();
        ws.dispose();
        schedule.dispose();
        settings.dispose();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.runAsync(db.close);
      }
    });

    testWidgets('Command Palette indexes Markdown notes and opens NoteEditorPage', (tester) async {
      final seeded = await tester.runAsync(() async {
        final (db, service, semId, subjectId) = await createDb();
        final ws = WorkspaceProvider(db: service);
        await ws.syncSemester(semId);
        return (db, semId, subjectId, ws);
      });
      final (db, semId, _, ws) = seeded!;
      final schedule = _TestScheduleProvider(semesterId: semId, seed: const []);
      final settings = SettingsProvider();

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
              ChangeNotifierProvider<WorkspaceProvider>.value(value: ws),
              ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ],
            child: MaterialApp(
              theme: buildLightTheme(settings.seedColor),
              home: const HomePage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('搜索或跳转…'));
        await tester.pumpAndSettle();

        await tester.enterText(find.byType(TextField), '拥塞控制');
        await tester.pumpAndSettle();

        expect(find.text('Markdown 速记'), findsOneWidget);
        expect(find.text('拥塞控制与 AIMD 速记'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        // 打开已有速记默认进入清爽沉浸阅读模式，不重复显示左右两栏编辑框
        expect(find.text('速记阅读'), findsOneWidget);
        expect(find.text('编辑 (Ctrl+E)'), findsOneWidget);
        expect(find.byType(TextField), findsNothing);
      } finally {
        tester.view.resetPhysicalSize();
        ws.dispose();
        schedule.dispose();
        settings.dispose();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.runAsync(db.close);
      }
    });

    testWidgets('NoteEditorPage renders bold nested inline code cleanly without literal backticks', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(const Color(0xFFC6613F)),
            home: NoteEditorPage(
              subjectId: 'subj-ds',
              subjectName: '数据结构',
              existing: CourseNote(
                subjectId: 'subj-ds',
                title: '排序复杂度',
                markdown: '- 建堆复杂度为 **`O(n)`** 而非 `O(n log n)`。',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('O(n)'), findsOneWidget);
        expect(find.text('O(n log n)'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(SelectionArea),
            matching: find.textContaining('`O(n)`'),
          ),
          findsNothing,
        );
      } finally {
        tester.view.resetPhysicalSize();
      }
    });

    test('DatabaseService getNotesBySemester, Task undo restore & WorkspaceProvider deleteSubject cascade', () async {
      final (db, service, semId, subjectId) = await createDb();
      addTearDown(db.close);

      final ws = WorkspaceProvider(db: service);
      addTearDown(ws.dispose);
      await ws.syncSemester(semId);

      // 验证学期速记聚合查询
      final semNotes = await service.getNotesBySemester(semId);
      expect(semNotes.length, 1);
      expect(semNotes.first.title, '拥塞控制与 AIMD 速记');
      expect(ws.semesterNotes.length, 1);

      // 验证 DDL 删除 + 撤销恢复保留 deleted_at IS NULL
      final task = ws.tasks.single;
      await ws.deleteTaskEvent(task.id);
      expect(ws.tasks, isEmpty);
      await ws.saveTaskEvent(task);
      expect(ws.tasks.length, 1);
      expect(ws.tasks.first.title, 'Wireshark 实验提交');

      // 验证课程删除级联清理（排课、速记、题库软删除 + 刷新状态）
      await ws.deleteSubject(subjectId);
      expect(ws.subjects, isEmpty);
      expect(ws.semesterNotes, isEmpty);
      expect(ws.questionsForSubject(subjectId), isEmpty);
      // 关联的 DDL 按设计保留为通用事项（subject_id 置空）
      final tasksAfter = await service.getTaskEvents(semesterId: semId);
      expect(tasksAfter.length, 1);
      expect(tasksAfter.first.subjectId, isNull);
    });
  });
}

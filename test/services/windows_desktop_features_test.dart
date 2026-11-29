import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/home_page.dart';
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

      final legacyDb = File(p.join(legacyDir.path, 'schedule.db'));
      await legacyDb.writeAsString('legacy-sqlite-bytes');

      final resolved = await DatabaseService.resolveDatabaseFilePath(
        forceWindowsMode: true,
        appSupportDirResolver: () async => supportDir.path,
        legacyDbDirResolver: () async => legacyDir.path,
      );

      expect(resolved, p.join(supportDir.path, 'databases', 'schedule.db'));
      expect(await File(resolved).exists(), isTrue);
      expect(await File(resolved).readAsString(), 'legacy-sqlite-bytes');

      // 再次解析时不得覆盖已有新库
      await File(resolved).writeAsString('new-appdata-bytes');
      await legacyDb.writeAsString('stale-legacy-bytes');
      final resolvedAgain = await DatabaseService.resolveDatabaseFilePath(
        forceWindowsMode: true,
        appSupportDirResolver: () async => supportDir.path,
        legacyDbDirResolver: () async => legacyDir.path,
      );
      expect(await File(resolvedAgain).readAsString(), 'new-appdata-bytes');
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
  });
}

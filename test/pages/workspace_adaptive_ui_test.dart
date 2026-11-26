import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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

  Future<(Database, DatabaseService, String, String)> createSeededDb() async {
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
      id: 'subj-ds',
      semesterId: semId,
      name: '数据结构',
      teacher: '马老师',
      colorValue: 0xFF2196F3,
    );
    await service.upsertSubject(subject);
    await service.upsertScheduleSlot(
      ScheduleSlot(
        id: 'slot-ds-1',
        subjectId: subject.id,
        day: DateTime.monday,
        startPeriod: 1,
        duration: 2,
        room: '厚德楼A202',
        activeWeeks: const [1, 2, 3, 4],
      ),
    );
    await service.upsertTaskEvent(
      TaskEvent(
        id: 'task-ds-1',
        semesterId: semId,
        subjectId: subject.id,
        kind: TaskEventKind.exam,
        title: '数据结构期中测验',
        dueAt: DateTime.now().add(const Duration(days: 2)),
        location: 'A202',
      ),
    );
    await service.upsertCourseNote(
      CourseNote(
        id: 'note-ds-1',
        subjectId: subject.id,
        title: '二叉树遍历要点',
        markdown: '# 遍历方式\n- 前序\n- 中序\n- 后序',
        isPinned: true,
      ),
    );
    await service.insertQuizQuestions([
      QuizQuestion(
        id: 'q-ds-1',
        subjectId: subject.id,
        chapter: '树与二叉树',
        kind: QuizQuestionKind.single,
        stem: '二叉搜索树的中序遍历结果一定是？',
        options: const {'A': '有序序列', 'B': '逆序序列', 'C': '层序序列'},
        answer: 'A',
        explanation: '左 < 根 < 右，因此中序遍历天然递增有序。',
      ),
    ]);
    return (db, service, semId, subject.id);
  }

  Widget wrapApp({
    required ScheduleProvider schedule,
    required WorkspaceProvider workspace,
    required SettingsProvider settings,
    required Widget home,
  }) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
        ChangeNotifierProvider<WorkspaceProvider>.value(value: workspace),
        ChangeNotifierProvider<SettingsProvider>.value(value: settings),
      ],
      child: MaterialApp(
        theme: buildLightTheme(settings.seedColor),
        darkTheme: buildDarkTheme(settings.seedColor),
        home: home,
      ),
    );
  }

  testWidgets(
    'Android phone width (<840px) uses bottom NavigationBar and navigates into SubjectSpace',
    (tester) async {
      final seeded = await tester.runAsync(() async {
        final (db, service, semId, subjectId) = await createSeededDb();
        final workspace = WorkspaceProvider(db: service);
        await workspace.syncSemester(semId);
        final courses = await service.getCoursesBySet(semId);
        return (db, service, semId, subjectId, workspace, courses);
      });
      final (db, _, semId, subjectId, workspace, courses) = seeded!;
      final schedule = _TestScheduleProvider(semesterId: semId, seed: courses);
      final settings = SettingsProvider();

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          wrapApp(
            schedule: schedule,
            workspace: workspace,
            settings: settings,
            home: const HomePage(),
          ),
        );
        await tester.pumpAndSettle();

        // 窄屏显示底部 NavigationBar，不显示桌面侧边栏
        expect(find.byType(NavigationBar), findsOneWidget);
        expect(find.text('本地模式 · 云同步筹备中'), findsNothing);

        // 切换到「今日」能看到 DDL/考试倒计时
        await tester.tap(find.text('今日'));
        await tester.pumpAndSettle();
        expect(find.text('数据结构期中测验'), findsOneWidget);

        // 切换到「课程」并进入「数据结构」课程专属空间
        await tester.tap(find.text('课程'));
        await tester.pumpAndSettle();
        expect(find.text('数据结构'), findsOneWidget);

        await tester.tap(find.text('数据结构'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)),
        );
        await tester.pumpAndSettle();
        expect(find.text('概览'), findsOneWidget);

        // 切换到速记标签，确认窄屏四段按钮全部可见且无需横向滚动即可点击
        await tester.tap(find.text('速记(1)'));
        await tester.pumpAndSettle();
        expect(find.text('二叉树遍历要点'), findsOneWidget);
        expect(subjectId, 'subj-ds');
      } finally {
        tester.view.resetPhysicalSize();
        workspace.dispose();
        schedule.dispose();
        settings.dispose();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.runAsync(db.close);
      }
    },
  );

  testWidgets(
    'Windows desktop width (>=840px) renders sidebar & Master-Detail SubjectSpace without overflow',
    (tester) async {
      final seeded = await tester.runAsync(() async {
        final (db, service, semId, subjectId) = await createSeededDb();
        final workspace = WorkspaceProvider(db: service);
        await workspace.syncSemester(semId);
        final courses = await service.getCoursesBySet(semId);
        return (db, service, semId, subjectId, workspace, courses);
      });
      final (db, _, semId, subjectId, workspace, courses) = seeded!;
      final schedule = _TestScheduleProvider(semesterId: semId, seed: courses);
      final settings = SettingsProvider();

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          wrapApp(
            schedule: schedule,
            workspace: workspace,
            settings: settings,
            home: const HomePage(),
          ),
        );
        await tester.pumpAndSettle();

        // 宽屏显示左侧固定边栏，无手机底栏
        expect(find.byType(NavigationBar), findsNothing);
        expect(find.text('本地模式 · 云同步筹备中'), findsOneWidget);
        expect(find.text('今日总览'), findsOneWidget);

        // 点击边栏课程直接切进 Master-Detail 双栏课程空间
        await tester.tap(find.text('数据结构').first);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)),
        );
        await tester.pumpAndSettle();
        expect(find.text('排课概览'), findsOneWidget);
        expect(find.text('DDL / 考试 (1)'), findsOneWidget);
        expect(subjectId, 'subj-ds');
      } finally {
        tester.view.resetPhysicalSize();
        workspace.dispose();
        schedule.dispose();
        settings.dispose();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.runAsync(db.close);
      }
    },
  );

  testWidgets(
    'QuizSessionPage grades objective answer and persists wrong attempt',
    (tester) async {
      final seeded = await tester.runAsync(() async {
        final (db, service, semId, subjectId) = await createSeededDb();
        final workspace = WorkspaceProvider(db: service);
        await workspace.syncSemester(semId);
        return (db, service, semId, subjectId, workspace);
      });
      final (db, service, semId, subjectId, workspace) = seeded!;
      final schedule = _TestScheduleProvider(
        semesterId: semId,
        seed: const [],
      );
      final settings = SettingsProvider();

      try {
        await tester.pumpWidget(
          wrapApp(
            schedule: schedule,
            workspace: workspace,
            settings: settings,
            home: QuizSessionPage(subjectId: subjectId, subjectName: '数据结构'),
          ),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pumpAndSettle();

        expect(find.text('二叉搜索树的中序遍历结果一定是？'), findsOneWidget);

        // 故意选错 B，验证立即反馈并写入错题本
        await tester.tap(find.text('逆序序列'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('回答有误'), findsOneWidget);

        final wrongList = await tester.runAsync(
          () => service.getQuizQuestionsBySubject(subjectId, wrongOnly: true),
        );
        expect(wrongList!.length, 1);
        expect(wrongList.first.id, 'q-ds-1');
      } finally {
        workspace.dispose();
        schedule.dispose();
        settings.dispose();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.runAsync(db.close);
      }
    },
  );
}

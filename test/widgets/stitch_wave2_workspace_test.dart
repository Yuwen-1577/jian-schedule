import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/workspace/ai_quiz_sheet.dart';
import 'package:simple_schedule/pages/workspace/note_editor_page.dart';
import 'package:simple_schedule/pages/workspace/quiz_session_page.dart';
import 'package:simple_schedule/pages/workspace/subject_space_view.dart';
import 'package:simple_schedule/pages/workspace/subjects_hub_page.dart';
import 'package:simple_schedule/pages/workspace/task_event_sheet.dart';
import 'package:simple_schedule/pages/workspace/today_workspace_page.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestScheduleProvider extends ScheduleProvider {
  _TestScheduleProvider({required this.semesterId, List<Course> seed = const []})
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

class _FlakyDatabaseService extends DatabaseService {
  _FlakyDatabaseService(super.db) : super.withDatabase();

  bool failSemesterReads = false;
  bool failSubjectDetailReads = false;

  @override
  Future<List<Subject>> getSubjectsBySemester(String semesterId) async {
    if (failSemesterReads) {
      throw StateError('simulated disk I/O error');
    }
    return super.getSubjectsBySemester(semesterId);
  }

  @override
  Future<List<ScheduleSlot>> getScheduleSlotsBySubject(String subjectId) async {
    if (failSubjectDetailReads) {
      throw StateError('simulated subject detail error');
    }
    return super.getScheduleSlotsBySubject(subjectId);
  }
}

Future<({Database raw, _FlakyDatabaseService db, String semId})>
_openTestDb() async {
  final raw = await databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: WorkspaceDatabaseSchema.version,
      singleInstance: false,
      onConfigure: DatabaseService.onConfigure,
      onCreate: DatabaseService.onCreate,
      onUpgrade: DatabaseService.onUpgrade,
    ),
  );
  final db = _FlakyDatabaseService(raw);
  final semId = (await db.getSemesters()).first.id;
  return (raw: raw, db: db, semId: semId);
}

Future<void> _pumpUntilFound(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 30; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump();
    if (finder.evaluate().isNotEmpty) break;
  }
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const seedColor = Color(0xFF8A4A35);

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Item 1 — TaskEventEditorSheet reminder selector & stale exam location', () {
    testWidgets(
      'selects 0 / 180 / 1440 reminder presets and preserves custom value while clearing exam location on DDL switch',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final savedEvents = <TaskEvent>[];

        Future<void> openSheet({TaskEvent? existing}) async {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(seedColor),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Center(
                    child: FilledButton(
                      onPressed: () => TaskEventEditorSheet.show(
                        ctx,
                        semesterId: 'sem-1',
                        subjects: const [],
                        existing: existing,
                        onSave: (e) async => savedEvents.add(e),
                      ),
                      child: const Text('OPEN_EDITOR'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('OPEN_EDITOR'));
          await tester.pumpAndSettle();
        }

        // 1. Select '不提醒' (0)
        await openSheet();
        await tester.enterText(find.byType(TextField).first, '无提醒作业');
        await tester.tap(find.text('不提醒'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存任务'));
        await tester.pumpAndSettle();
        expect(savedEvents.last.reminderMinutesBefore, 0);

        // 2. Select '提前 3 小时' (180)
        await openSheet();
        await tester.enterText(find.byType(TextField).first, '提前三小时作业');
        await tester.tap(find.text('提前 3 小时'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存任务'));
        await tester.pumpAndSettle();
        expect(savedEvents.last.reminderMinutesBefore, 180);

        // 3. Select '提前 1 天' (1440)
        await openSheet();
        await tester.enterText(find.byType(TextField).first, '提前一天考试');
        await tester.tap(find.text('提前 1 天'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存任务'));
        await tester.pumpAndSettle();
        expect(savedEvents.last.reminderMinutesBefore, 1440);

        // 4. Edit existing exam with location + custom 45m reminder, switch to DDL -> location cleared, 45m preserved
        final existingExam = TaskEvent(
          id: 'task-exam-1',
          semesterId: 'sem-1',
          kind: TaskEventKind.exam,
          title: '数据结构期末',
          dueAt: DateTime(2026, 6, 20, 9, 0),
          location: '厚德楼 A202',
          reminderMinutesBefore: 45,
        );
        await openSheet(existing: existingExam);
        expect(find.text('提前 45 分钟'), findsOneWidget);
        expect(find.text('厚德楼 A202'), findsOneWidget);

        await tester.tap(find.text('作业 DDL'));
        await tester.pumpAndSettle();
        expect(find.text('考场地点（可选）'), findsNothing);

        await tester.tap(find.text('更新任务'));
        await tester.pumpAndSettle();

        expect(savedEvents.last.kind, TaskEventKind.ddl);
        expect(savedEvents.last.location, isEmpty);
        expect(savedEvents.last.reminderMinutesBefore, 45);
      },
    );
  });

  group('Item 2 — Draft, quota, and 5-option quiz preservation', () {
    testWidgets(
      'SubjectSpaceView quiz editor preserves option E and answer E and supports adding option F',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final setup = (await tester.runAsync(() async {
          final env = await _openTestDb();
          final sub = Subject(
            id: 'sub-opt-e',
            semesterId: env.semId,
            name: '药理学',
            colorValue: 0xFF5C7C8A,
          );
          await env.db.upsertSubject(sub);
          final q5 = QuizQuestion(
            id: 'q-five-opt',
            subjectId: sub.id,
            chapter: '第一章',
            kind: QuizQuestionKind.single,
            stem: '下列哪项属于五选项测试题的正确答案？',
            options: const {
              'A': '干扰项 A',
              'B': '干扰项 B',
              'C': '干扰项 C',
              'D': '干扰项 D',
              'E': '正确项 E',
            },
            answer: 'E',
            explanation: '原解析',
          );
          await env.db.insertQuizQuestions([q5]);
          final ws = WorkspaceProvider(
            db: env.db,
            onScheduleTaskReminders: (_) async {},
          );
          await ws.syncSemester(env.semId);
          await ws.loadSubjectDetail(sub.id);
          return (env: env, sub: sub, ws: ws);
        }))!;

        final schedule = _TestScheduleProvider(semesterId: setup.env.semId);
        addTearDown(() async {
          setup.ws.dispose();
          schedule.dispose();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.runAsync(setup.env.raw.close);
        });

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<WorkspaceProvider>.value(value: setup.ws),
              ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
            ],
            child: MaterialApp(
              theme: buildLightTheme(seedColor),
              home: Scaffold(
                body: SubjectSpaceView(subjectId: setup.sub.id),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Switch to Quiz tab and open the edit dialog on the 5-option question
        await tester.tap(find.text('刷题 (1)'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('编辑题目'));
        await tester.pumpAndSettle();

        // Option E field and FilterChip E must be present
        expect(find.text('正确项 E'), findsOneWidget);
        expect(find.widgetWithText(FilterChip, 'E'), findsOneWidget);
        final chipE = tester.widget<FilterChip>(
          find.widgetWithText(FilterChip, 'E'),
        );
        expect(chipE.selected, isTrue);

        // Adding option F is supported without disturbing A-E
        expect(find.text('添加选项 F'), findsOneWidget);
        await tester.tap(find.text('添加选项 F'));
        await tester.pumpAndSettle();
        expect(find.widgetWithText(FilterChip, 'F'), findsOneWidget);

        // Save changes without touching option E
        await tester.tap(find.text('保存修改'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pumpAndSettle();

        final reloaded = await tester.runAsync(
          () => setup.env.db.getQuizQuestionsBySubject(setup.sub.id),
        );
        expect(reloaded, hasLength(1));
        expect(reloaded!.first.options['E'], '正确项 E');
        expect(reloaded.first.answer, 'E');

        // Drain toast & sqflite FFI lock-warning timers cleanly.
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)),
        );
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 11));
      },
    );

    testWidgets(
      'AiQuizGenerateSheet asks for confirmation before discarding unimported preview questions',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final settings = SettingsProvider();
        addTearDown(settings.dispose);

        final sampleQ = QuizQuestion(
          id: 'ai-q-1',
          subjectId: 'sub-1',
          chapter: '第 1 章',
          kind: QuizQuestionKind.single,
          stem: 'AI 生成的待审阅题目？',
          options: const {'A': '是', 'B': '否'},
          answer: 'A',
        );

        await tester.pumpWidget(
          ChangeNotifierProvider<SettingsProvider>.value(
            value: settings,
            child: MaterialApp(
              theme: buildLightTheme(seedColor),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Center(
                    child: FilledButton(
                      onPressed: () => showDialog<int>(
                        context: ctx,
                        builder: (_) => Dialog(
                          child: SizedBox(
                            width: 620,
                            height: 640,
                            child: AiQuizGenerateSheet(
                              subjectId: 'sub-1',
                              subjectName: '操作系统',
                              notes: const [],
                              initialPreviewQuestions: [sampleQ],
                            ),
                          ),
                        ),
                      ),
                      child: const Text('OPEN_AI_QUIZ'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('OPEN_AI_QUIZ'));
        await tester.pumpAndSettle();
        expect(find.text('AI 生成的待审阅题目？'), findsOneWidget);

        // 1. Tapping close asks confirmation; canceling keeps preview questions
        await tester.tap(find.byTooltip('关闭'));
        await tester.pumpAndSettle();
        expect(find.text('放弃尚未导入的 AI 题目？'), findsOneWidget);

        await tester.tap(find.text('继续审阅'));
        await tester.pumpAndSettle();
        expect(find.text('AI 生成的待审阅题目？'), findsOneWidget);

        // 2. Tapping '重新配置' asks confirmation; confirming resets to config form
        await tester.tap(find.text('重新配置'));
        await tester.pumpAndSettle();
        expect(find.text('放弃尚未导入的 AI 题目？'), findsOneWidget);

        await tester.tap(find.text('放弃并重新配置'));
        await tester.pumpAndSettle();
        expect(find.text('AI 提纲一键出题'), findsOneWidget);
        expect(find.text('AI 生成的待审阅题目？'), findsNothing);
      },
    );

    testWidgets(
      'NoteEditorPage mobile edit mode provides cancel button with dirty confirmation and new-note save stays in Reading Mode',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        CourseNote? saved;
        final existing = CourseNote(
          id: 'note-mob-1',
          subjectId: 'sub-1',
          title: '原速记标题',
          markdown: '原正文内容',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(seedColor),
            home: NoteEditorPage(
              subjectId: 'sub-1',
              subjectName: '离散数学',
              existing: existing,
              onSave: (n) async => saved = n,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Enter edit mode on mobile, modify text, tap cancel ('取消编辑') -> dirty prompt
        await tester.tap(find.text('编辑'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).at(1), '未保存的新改动');
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('取消编辑'));
        await tester.pumpAndSettle();
        expect(find.text('放弃本次编辑？'), findsOneWidget);

        await tester.tap(find.text('放弃修改'));
        await tester.pumpAndSettle();
        expect(find.text('速记阅读'), findsOneWidget);
        expect(find.textContaining('原正文内容'), findsOneWidget);

        // New note save transitions cleanly into Reading Mode instead of popping
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(seedColor),
            home: NoteEditorPage(
              key: const ValueKey('new-note'),
              subjectId: 'sub-1',
              subjectName: '离散数学',
              onSave: (n) async => saved = n,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).first, '图论复习');
        await tester.enterText(find.byType(TextField).at(1), '- 欧拉回路判定');
        await tester.tap(find.text('保存'));
        await tester.pumpAndSettle();

        expect(saved?.title, '图论复习');
        expect(find.text('速记阅读'), findsOneWidget);
        expect(find.byType(TextField), findsNothing);

        await tester.pump(const Duration(seconds: 4));
        await tester.pump(const Duration(milliseconds: 300));
      },
    );
  });

  group('Item 3 — SubjectsHubPage, SubjectSpaceView & TodayWorkspacePage error recovery', () {
    testWidgets(
      'SubjectsHubPage shows loadError card with retry instead of fake empty semester',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final setup = (await tester.runAsync(() async {
          final env = await _openTestDb();
          await env.db.upsertSubject(
            Subject(
              id: 'sub-err-1',
              semesterId: env.semId,
              name: '编译原理',
              colorValue: 0xFF8A4A35,
            ),
          );
          env.db.failSemesterReads = true;
          final ws = WorkspaceProvider(
            db: env.db,
            onScheduleTaskReminders: (_) async {},
          );
          await ws.syncSemester(env.semId);
          return (env: env, ws: ws);
        }))!;
        final schedule = _TestScheduleProvider(semesterId: setup.env.semId);
        addTearDown(() async {
          setup.ws.dispose();
          schedule.dispose();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.runAsync(setup.env.raw.close);
        });

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<WorkspaceProvider>.value(value: setup.ws),
              ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
            ],
            child: MaterialApp(
              theme: buildLightTheme(seedColor),
              home: const Scaffold(body: SubjectsHubPage()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('加载课程数据失败'), findsOneWidget);
        expect(find.textContaining('本学期还没有课程'), findsNothing);
        expect(find.text('重试'), findsOneWidget);

        // Recover DB and tap retry -> real subject appears
        setup.env.db.failSemesterReads = false;
        await tester.tap(find.text('重试'));
        await _pumpUntilFound(tester, find.text('编译原理'));
        expect(find.text('编译原理'), findsOneWidget);
        expect(find.text('加载课程数据失败'), findsNothing);
      },
    );

    testWidgets(
      'SubjectSpaceView displays loadError retry banner and recovers on retry',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final setup = (await tester.runAsync(() async {
          final env = await _openTestDb();
          final sub = Subject(
            id: 'sub-detail-err',
            semesterId: env.semId,
            name: '人工智能导论',
            colorValue: 0xFF5C7C8A,
          );
          await env.db.upsertSubject(sub);
          await env.db.upsertScheduleSlot(
            ScheduleSlot(
              id: 'slot-ai-1',
              subjectId: sub.id,
              day: DateTime.tuesday,
              startPeriod: 3,
              duration: 2,
              room: '信息楼 401',
              activeWeeks: const [1, 2, 3],
            ),
          );
          final ws = WorkspaceProvider(
            db: env.db,
            onScheduleTaskReminders: (_) async {},
          );
          await ws.syncSemester(env.semId);
          env.db.failSubjectDetailReads = true;
          return (env: env, sub: sub, ws: ws);
        }))!;
        final schedule = _TestScheduleProvider(semesterId: setup.env.semId);
        addTearDown(() async {
          setup.ws.dispose();
          schedule.dispose();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.runAsync(setup.env.raw.close);
        });

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<WorkspaceProvider>.value(value: setup.ws),
              ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
            ],
            child: MaterialApp(
              theme: buildLightTheme(seedColor),
              home: Scaffold(body: SubjectSpaceView(subjectId: setup.sub.id)),
            ),
          ),
        );
        await _pumpUntilFound(tester, find.text('重试'));

        expect(find.textContaining('课程详情加载失败'), findsOneWidget);
        expect(find.text('重试'), findsOneWidget);

        setup.env.db.failSubjectDetailReads = false;
        await tester.tap(find.text('重试'));
        await _pumpUntilFound(tester, find.textContaining('信息楼 401'));
        expect(find.textContaining('信息楼 401'), findsOneWidget);
        expect(find.textContaining('课程详情加载失败'), findsNothing);
      },
    );

    testWidgets(
      'TodayWorkspacePage shows workspace loadError banner instead of fake empty DDL state',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final setup = (await tester.runAsync(() async {
          final env = await _openTestDb();
          env.db.failSemesterReads = true;
          final ws = WorkspaceProvider(
            db: env.db,
            onScheduleTaskReminders: (_) async {},
          );
          await ws.syncSemester(env.semId);
          return (env: env, ws: ws);
        }))!;
        final schedule = _TestScheduleProvider(semesterId: setup.env.semId);
        addTearDown(() async {
          setup.ws.dispose();
          schedule.dispose();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.runAsync(setup.env.raw.close);
        });

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<WorkspaceProvider>.value(value: setup.ws),
              ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
            ],
            child: MaterialApp(
              theme: buildLightTheme(seedColor),
              home: const Scaffold(body: TodayWorkspacePage()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('工作台数据加载失败'), findsOneWidget);
        expect(find.text('重试'), findsOneWidget);
        expect(find.text('当前没有待办 DDL 或考试安排'), findsNothing);
      },
    );
  });

  group('Item 4 — QuizSessionPage non-color feedback, liveRegion & WCAG 2.1.4 shortcuts', () {
    testWidgets(
      'renders check/cancel icons and labels on graded options and honors shortcut toggle and Ctrl+C guard',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final semantics = tester.ensureSemantics();
        try {
          final setup = (await tester.runAsync(() async {
            final env = await _openTestDb();
            final sub = Subject(
              id: 'sub-a11y-quiz',
              semesterId: env.semId,
              name: '计算机网络',
              colorValue: 0xFF5C7C8A,
            );
            await env.db.upsertSubject(sub);
            await env.db.insertQuizQuestions([
              QuizQuestion(
                id: 'q-a11y-1',
                subjectId: sub.id,
                chapter: '应用层',
                kind: QuizQuestionKind.single,
                stem: 'HTTPS 默认端口号是多少？',
                options: const {'A': '443', 'B': '80', 'C': '22', 'D': '53'},
                answer: 'A',
                explanation: 'HTTPS 默认端口 443。',
              ),
            ]);
            final ws = WorkspaceProvider(
              db: env.db,
              onScheduleTaskReminders: (_) async {},
            );
            await ws.syncSemester(env.semId);
            await ws.loadSubjectDetail(sub.id);
            return (env: env, sub: sub, ws: ws);
          }))!;
          addTearDown(() async {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 100)),
            );
            setup.ws.dispose();
            await tester.runAsync(setup.env.raw.close);
          });

          await tester.pumpWidget(
            ChangeNotifierProvider<WorkspaceProvider>.value(
              value: setup.ws,
              child: MaterialApp(
                theme: buildLightTheme(seedColor),
                home: QuizSessionPage(
                  subjectId: setup.sub.id,
                  subjectName: setup.sub.name,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.text('HTTPS 默认端口号是多少？'), findsOneWidget);

          // 1. Ctrl+C must NOT trigger option C submission
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pumpAndSettle();
          expect(find.textContaining('回答有误'), findsNothing);
          expect(find.text('回答正确'), findsNothing);

          // 2. Pausing single-key shortcuts blocks pressing 'B'
          await tester.tap(find.byTooltip('单键快捷键已开启（点击暂停）'));
          await tester.pumpAndSettle();
          await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
          await tester.pumpAndSettle();
          expect(find.textContaining('回答有误'), findsNothing);

          // 3. Re-enabling shortcuts allows pressing 'B' (wrong) and displays non-color icons + labels
          await tester.tap(find.byTooltip('单键快捷键已暂停（点击开启）'));
          await tester.pumpAndSettle();
          await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
          await _pumpUntilFound(tester, find.textContaining('回答有误'));

          // Correct option A shows check icon + '正确', wrong option B shows cancel icon + '错误'
          expect(find.text('正确'), findsOneWidget);
          expect(find.text('错误'), findsOneWidget);
          // Header stat pills + option tile indicators -> at least 2 check_circle_outline & 2 cancel_outlined
          expect(
            find.byIcon(Icons.check_circle_outline),
            findsAtLeastNWidgets(2),
          );
          expect(find.byIcon(Icons.cancel_outlined), findsAtLeastNWidgets(2));

          // Verify liveRegion semantics on grading feedback banner
          final feedbackNode = tester.getSemantics(find.textContaining('回答有误'));
          expect(
            feedbackNode.getSemanticsData().flagsCollection.isLiveRegion,
            isTrue,
          );

          // Drain sqflite FFI lock-warning timers cleanly
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 200)),
          );
          await tester.pumpAndSettle();
          await tester.pump(const Duration(seconds: 11));
        } finally {
          semantics.dispose();
        }
      },
    );
  });
}

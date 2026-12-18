import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/workspace/note_editor_page.dart';
import 'package:simple_schedule/pages/workspace/quiz_session_page.dart';
import 'package:simple_schedule/pages/workspace/task_event_sheet.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:simple_schedule/widgets/ai_assistant_sheet.dart';
import 'package:simple_schedule/widgets/course_card.dart';
import 'package:simple_schedule/widgets/week_grid.dart';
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

class _SlowRecordWorkspaceProvider extends WorkspaceProvider {
  _SlowRecordWorkspaceProvider({
    required super.db,
    required this.gate,
  });

  final Completer<void> gate;
  int recordCalls = 0;

  @override
  Future<void> recordQuizResult({
    required String subjectId,
    required String questionId,
    required bool correct,
  }) async {
    recordCalls++;
    await gate.future;
  }
}

class _StaticAiGateway implements AiGateway {
  _StaticAiGateway(this._response);
  final String _response;

  @override
  Future<String> complete({
    required String systemPrompt,
    required String userPrompt,
    List<int>? imageBytes,
    String? imageMimeType,
    List<AiImagePayload>? extraImages,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
  }) async => _response;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Track B2 — P2-4.4 Database & Provider Resilience', () {
    test(
      'DatabaseService clears failed init Future so subsequent retry succeeds',
      () async {
        var attempts = 0;
        Database? opened;
        final service = DatabaseService.withOpener(() async {
          attempts++;
          if (attempts == 1) {
            throw StateError('transient file lock');
          }
          opened = await databaseFactoryFfi.openDatabase(
            inMemoryDatabasePath,
            options: OpenDatabaseOptions(
              version: WorkspaceDatabaseSchema.version,
              singleInstance: false,
              onCreate: (db, _) async {
                await WorkspaceDatabaseSchema.createV5Tables(db);
                await WorkspaceDatabaseSchema.seedDefaultWorkspace(db);
              },
            ),
          );
          return opened!;
        });
        addTearDown(() async => opened?.close());

        await expectLater(service.database, throwsA(isA<StateError>()));
        final db = await service.database;
        expect(db.isOpen, isTrue);
        expect(attempts, 2);
      },
    );

    test(
      'partial unique indexes deduplicate legacy duplicates and block active collisions',
      () async {
        final ctx = await _openInMemoryDb();
        addTearDown(ctx.raw.close);

        // 先移除索引模拟旧库残留重复数据，再调用 ensureUniqueConstraints 验证自动清理并建回索引
        await ctx.raw.execute(
          'DROP INDEX IF EXISTS uq_time_slots_active_period',
        );
        final t1 = DateTime.utc(2026, 9, 1, 8, 0).toIso8601String();
        final t2 = DateTime.utc(2026, 9, 2, 8, 0).toIso8601String();
        await ctx.raw.insert('semester_time_slots', {
          'id': 'dup-slot-newer',
          'semester_id': defaultSetId,
          'period': 1,
          'start_time': '08:05',
          'end_time': '08:50',
          'created_at': t2,
          'updated_at': t2,
          'sync_status': 1,
        });

        await WorkspaceDatabaseSchema.ensureUniqueConstraints(ctx.raw);

        final activeP1 = await ctx.raw.query(
          'semester_time_slots',
          where: 'semester_id = ? AND period = 1 AND deleted_at IS NULL',
          whereArgs: [defaultSetId],
        );
        expect(activeP1.length, 1);

        // 唯一索引生效：再次插入活动 period=1 必须抛出 DatabaseException
        await expectLater(
          ctx.raw.insert('semester_time_slots', {
            'id': 'dup-slot-conflict',
            'semester_id': defaultSetId,
            'period': 1,
            'start_time': '08:10',
            'end_time': '08:55',
            'created_at': t1,
            'updated_at': t1,
            'sync_status': 1,
          }),
          throwsA(isA<DatabaseException>()),
        );
      },
    );

    test(
      'applyRemoteChanges validates row ranges and replaces conflicting active time slot safely',
      () async {
        final ctx = await _openInMemoryDb();
        addTearDown(ctx.raw.close);

        await ctx.db.upsertSubject(
          Subject(
            id: 'sub-valid',
            semesterId: defaultSetId,
            name: '计算机网络',
            colorValue: presetColors[0],
          ),
        );

        final nowIso = DateTime.utc(2026, 10, 5, 12, 0).toIso8601String();
        final applied = await ctx.db.applyRemoteChanges({
          'schedule_slots': [
            {
              // day=99 超范围 -> 必须被范围校验跳过
              'id': 'bad-slot',
              'subject_id': 'sub-valid',
              'day': 99,
              'start_period': 1,
              'duration': 2,
              'room': 'X',
              'active_weeks': [1],
              'created_at': nowIso,
              'updated_at': nowIso,
            },
          ],
          'task_events': [
            {
              // 非法 kind -> 必须被跳过
              'id': 'bad-task',
              'semester_id': defaultSetId,
              'kind': 'invalid_kind',
              'title': '非法任务',
              'due_at': nowIso,
              'created_at': nowIso,
              'updated_at': nowIso,
            },
          ],
          'semester_time_slots': [
            {
              // 不同 id 的远端 period=1 活动行：应自动软删旧本地行再安全落库，不撞唯一索引
              'id': 'remote-slot-p1',
              'semester_id': defaultSetId,
              'period': 1,
              'start_time': '08:15',
              'end_time': '09:00',
              'created_at': nowIso,
              'updated_at': nowIso,
            },
          ],
        });

        expect(applied, 1);
        final slots = await ctx.db.getTimeSlots(semesterId: defaultSetId);
        expect(slots.firstWhere((s) => s.period == 1).startTime, '08:15');
        final tasks = await ctx.db.getTaskEvents(semesterId: defaultSetId);
        expect(tasks, isEmpty);
      },
    );

    test(
      'ScheduleProvider records loadError gracefully and tolerates dispose mid-load',
      () async {
        SharedPreferences.setMockInitialValues({});
        final failingDb = DatabaseService.withOpener(
          () async => throw StateError('disk busy'),
        );
        final provider = ScheduleProvider(db: failingDb);
        await provider.loadData();
        expect(provider.initialized, isFalse);
        expect(provider.loadError, contains('disk busy'));

        // dispose 后再次触发异步/同步更新不抛 FlutterError
        provider.dispose();
        provider.setWeek(3);

        final settings = SettingsProvider();
        settings.dispose();
        await settings.setShowWeekends(false);
      },
    );
  });

  group('Track B2 — P2-4.2 Desktop & General UI Polish', () {
    testWidgets(
      'QuizSessionPage locks flashcard grading while persistence is pending',
      (tester) async {
        final gate = Completer<void>();
        final setup = await tester.runAsync(() async {
          final ctx = await _openInMemoryDb();
          await ctx.db.upsertSubject(
            Subject(
              id: 'sub-fc',
              semesterId: defaultSetId,
              name: '数据结构',
              colorValue: presetColors[0],
            ),
          );
          await ctx.db.insertQuizQuestions([
            QuizQuestion(
              id: 'fc-1',
              subjectId: 'sub-fc',
              chapter: '第1章',
              kind: QuizQuestionKind.flashcard,
              stem: '什么是红黑树？',
              answer: '自平衡二叉搜索树',
            ),
            QuizQuestion(
              id: 'fc-2',
              subjectId: 'sub-fc',
              chapter: '第1章',
              kind: QuizQuestionKind.flashcard,
              stem: '什么是哈希碰撞？',
              answer: '不同键映射到同桶',
            ),
          ]);
          final ws = _SlowRecordWorkspaceProvider(db: ctx.db, gate: gate);
          await ws.syncSemester(defaultSetId, force: true);
          await ws.loadSubjectDetail('sub-fc');
          return (raw: ctx.raw, ws: ws);
        });
        final s = setup!;
        addTearDown(() async => tester.runAsync(s.raw.close));

        await tester.pumpWidget(
          ChangeNotifierProvider<WorkspaceProvider>.value(
            value: s.ws,
            child: MaterialApp(
              theme: buildLightTheme(intToColor(presetColors[0])),
              home: const QuizSessionPage(
                subjectId: 'sub-fc',
                subjectName: '数据结构',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('翻看参考答案'));
        await tester.pumpAndSettle();

        // 连续快速点击两次「已掌握 · 下一题」：第二次应被 _grading 锁拦截
        await tester.tap(find.text('已掌握 · 下一题'));
        await tester.pump();
        await tester.tap(find.text('保存中…'), warnIfMissed: false);
        await tester.pump();
        expect(s.ws.recordCalls, 1);

        gate.complete();
        await tester.pumpAndSettle();
        expect(s.ws.recordCalls, 1);
      },
    );

    testWidgets(
      'TaskEventEditorSheet and NoteEditorPage retain draft when persistence throws',
      (tester) async {
        var shouldFail = true;
        TaskEvent? persistedTask;

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(intToColor(presetColors[0])),
            home: Builder(
              builder: (context) => Scaffold(
                body: Column(
                  children: [
                    FilledButton(
                      onPressed: () => TaskEventEditorSheet.show(
                        context,
                        semesterId: defaultSetId,
                        subjects: const [],
                        onSave: (event) async {
                          if (shouldFail) throw StateError('disk full');
                          persistedTask = event;
                        },
                      ),
                      child: const Text('OPEN_TASK'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => NoteEditorPage(
                            subjectId: 'sub-1',
                            subjectName: '高等数学',
                            onSave: (note) async {
                              if (shouldFail) throw StateError('disk full');
                            },
                          ),
                        ),
                      ),
                      child: const Text('OPEN_NOTE'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. TaskEventEditorSheet 保存失败不关闭、保留草稿
        await tester.tap(find.text('OPEN_TASK'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).first, '不能丢失的实验 DDL');
        await tester.tap(find.text('保存任务'));
        await tester.pumpAndSettle();
        expect(find.text('新建日程任务'), findsOneWidget);
        expect(find.textContaining('草稿已保留'), findsOneWidget);
        expect(find.text('不能丢失的实验 DDL'), findsOneWidget);

        shouldFail = false;
        await tester.tap(find.text('保存任务'));
        await tester.pumpAndSettle();
        expect(find.text('新建日程任务'), findsNothing);
        expect(persistedTask?.title, '不能丢失的实验 DDL');

        // 2. NoteEditorPage 保存失败不关闭、保留 Markdown 正文草稿
        shouldFail = true;
        await tester.tap(find.text('OPEN_NOTE'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).first, '线代期末提纲');
        await tester.enterText(find.byType(TextField).at(1), '## 特征值与特征向量');
        await tester.tap(find.textContaining('保存'));
        await tester.pumpAndSettle();
        expect(find.text('线代期末提纲'), findsOneWidget);
        expect(find.text('## 特征值与特征向量'), findsOneWidget);

        // 消耗错误 Toast 的定时关闭器
        await tester.pump(const Duration(seconds: 4));
        await tester.pump(const Duration(milliseconds: 300));
      },
    );

    testWidgets(
      'CourseCard Semantics includes weekday, periods, weeks, and selected state',
      (tester) async {
        final semanticsHandle = tester.ensureSemantics();
        try {
          final course = Course(
            id: 'c-a11y',
            name: '操作系统',
            room: '教二305',
            teacher: '周老师',
            day: 3,
            startPeriod: 5,
            duration: 2,
            activeWeeks: const [1, 2, 3, 4],
            colorValue: presetColors[0],
            scheduleSetId: defaultSetId,
          );

          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(intToColor(presetColors[0])),
              home: Scaffold(
                body: CourseCard(
                  course: course,
                  width: 140,
                  height: 120,
                  selected: true,
                  stackCount: 2,
                  onTap: () {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final cardFinder = find.bySemanticsLabel(RegExp('操作系统'));
          expect(cardFinder, findsOneWidget);
          final node = tester.getSemantics(cardFinder);
          expect(node.label, contains('操作系统'));
          expect(node.label, contains('周三'));
          expect(node.label, contains('第5到6节'));
          expect(node.label, contains('教二305'));
          expect(node.label, contains('另有1门重叠课程'));
          expect(
            node,
            matchesSemantics(
              hasSelectedState: true,
              isSelected: true,
              isButton: true,
              isFocusable: true,
              hasFocusAction: true,
              hasTapAction: true,
              label: node.label,
            ),
          );
        } finally {
          semanticsHandle.dispose();
        }
      },
    );

    testWidgets(
      'WeekGrid updates today highlight when periodic clock crosses midnight',
      (tester) async {
        var fakeNow = DateTime(2026, 9, 7, 23, 59, 30); // 周一 23:59
        final setup = await tester.runAsync(() async {
          SharedPreferences.setMockInitialValues({});
          final ctx = await _openInMemoryDb();
          final settings = SettingsProvider();
          await settings.init();
          final schedule = ScheduleProvider(db: ctx.db);
          await schedule.loadData();
          await schedule.setSemesterStart(DateTime(2026, 9, 7));
          return (raw: ctx.raw, settings: settings, schedule: schedule);
        });
        final s = setup!;
        addTearDown(() async => tester.runAsync(s.raw.close));

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider.value(value: s.settings),
              ChangeNotifierProvider.value(value: s.schedule),
            ],
            child: MaterialApp(
              theme: buildLightTheme(s.settings.seedColor),
              home: Scaffold(
                body: WeekGrid(week: 1, clock: () => fakeNow),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.bySemanticsLabel(RegExp('9月7日.*今天')), findsOneWidget);

        // 跨过午夜到 9月8日 周二
        fakeNow = DateTime(2026, 9, 8, 0, 1, 0);
        await tester.pump(const Duration(minutes: 1));
        expect(find.bySemanticsLabel(RegExp('9月8日.*今天')), findsOneWidget);
      },
    );

    testWidgets(
      'AiAssistantSheet deduplicates repeated show() calls and avoids preview footer overflow at 320dp + 1.4x font',
      (tester) async {
        final setup = await tester.runAsync(() async {
          SharedPreferences.setMockInitialValues({});
          final ctx = await _openInMemoryDb();
          final settings = SettingsProvider();
          await settings.init();
          final schedule = ScheduleProvider(db: ctx.db);
          await schedule.loadData();
          final workspace = WorkspaceProvider(db: ctx.db);
          await workspace.syncSemester(schedule.activeSetId, force: true);
          return (
            raw: ctx.raw,
            db: ctx.db,
            settings: settings,
            schedule: schedule,
            workspace: workspace,
          );
        });
        final s = setup!;
        addTearDown(() async => tester.runAsync(s.raw.close));

        final gateway = _StaticAiGateway(
          jsonEncode({
            'workflowKind': 'notice_schedule_ddl',
            'summary': '识别 1 条任务',
            'taskEvents': [
              {
                'subjectName': '编译原理',
                'kind': 'ddl',
                'title': '词法分析作业',
                'dueAt': '2026-10-20 23:59',
              },
            ],
          }),
        );

        tester.view.physicalSize = const Size(320, 680);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late BuildContext hostContext;
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider.value(value: s.settings),
              ChangeNotifierProvider.value(value: s.schedule),
              ChangeNotifierProvider.value(value: s.workspace),
            ],
            child: MaterialApp(
              theme: buildLightTheme(s.settings.seedColor),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(1.4),
                ),
                child: child!,
              ),
              home: Builder(
                builder: (ctx) {
                  hostContext = ctx;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 第一次打开 AI 工作台
        unawaited(
          AiAssistantSheet.show(
            hostContext,
            initialPrompt: '第一段提示',
            gatewayOverride: gateway,
            dbOverride: s.db,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AiAssistantSheet), findsOneWidget);

        // 第二次重复调用 show()：绝不叠加第二个 Sheet，而是将文本合入当前工作台
        await AiAssistantSheet.show(
          hostContext,
          initialPrompt: '追加分享文本',
          gatewayOverride: gateway,
          dbOverride: s.db,
        );
        await tester.pumpAndSettle();
        expect(find.byType(AiAssistantSheet), findsOneWidget);
        expect(find.textContaining('追加分享文本'), findsOneWidget);

        // 进入预览阶段验证 320dp + 1.4x 字体下头部与底栏零溢出
        await tester.tap(find.text('开始分析预览'));
        await tester.pumpAndSettle();
        expect(find.textContaining('确认写入'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}

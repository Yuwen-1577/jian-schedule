import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/ai/ai_chat_models.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/workspace/note_editor_page.dart';
import 'package:simple_schedule/pages/workspace/quiz_session_page.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/theme/responsive.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:simple_schedule/widgets/ai_chat/ai_plan_preview_card.dart';
import 'package:simple_schedule/widgets/course_card.dart';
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

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  const defaultTerracottaSeed = Color(0xFF8A4A35);

  group('WCAG AA Color System & Responsive Breakpoints', () {
    test('dark terracotta primary and all WorkspaceColors meet WCAG AA >= 4.5:1', () {
      final lightTheme = buildLightTheme(defaultTerracottaSeed);
      final darkTheme = buildDarkTheme(defaultTerracottaSeed);

      expect(
        wcagContrastRatio(
          darkTheme.colorScheme.primary,
          darkTheme.colorScheme.onPrimary,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        wcagContrastRatio(
          darkTheme.colorScheme.primary,
          darkTheme.colorScheme.surface,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        wcagContrastRatio(
          lightTheme.colorScheme.primary,
          lightTheme.colorScheme.onPrimary,
        ),
        greaterThanOrEqualTo(4.5),
      );

      for (final ws in [WorkspaceColors.light, WorkspaceColors.dark]) {
        expect(
          wcagContrastRatio(ws.urgent, ws.urgentBg),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          wcagContrastRatio(ws.exam, ws.examBg),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          wcagContrastRatio(ws.done, ws.doneBg),
          greaterThanOrEqualTo(4.5),
        );
      }
    });

    test('all 12 Morandi presetColors meet >= 4.5:1 via ensureAccessibleAccent in light & dark', () {
      for (final presetVal in presetColors) {
        final preset = intToColor(presetVal);
        final lightBg = Color.alphaBlend(
          preset.withValues(alpha: 0.24),
          WorkspaceColors.light.cardBg,
        );
        final lightAccent = ensureAccessibleAccent(
          preset,
          lightBg,
          isDark: false,
          minContrast: 4.5,
        );
        expect(
          wcagContrastRatio(lightAccent, lightBg),
          greaterThanOrEqualTo(4.5),
          reason: 'Light preset #${preset.toARGB32().toRadixString(16)} contrast',
        );

        final darkTint = HSLColor.fromColor(preset).withLightness(0.24).toColor();
        final darkBg = Color.alphaBlend(
          darkTint.withValues(alpha: 0.28),
          WorkspaceColors.dark.cardBg,
        );
        final darkAccent = ensureAccessibleAccent(
          preset,
          darkBg,
          isDark: true,
          minContrast: 4.5,
        );
        expect(
          wcagContrastRatio(darkAccent, darkBg),
          greaterThanOrEqualTo(4.5),
          reason: 'Dark preset #${preset.toARGB32().toRadixString(16)} contrast',
        );
      }
    });

    test('isDesktopSize rejects landscape phones and narrow viewports', () {
      expect(isDesktopSize(const Size(850, 390)), isFalse);
      expect(isDesktopSize(const Size(932, 430)), isFalse);
      expect(isDesktopSize(const Size(320, 568)), isFalse);
      expect(isDesktopSize(const Size(839, 720)), isFalse);
      expect(isDesktopSize(const Size(840, 500)), isTrue);
      expect(isDesktopSize(const Size(1280, 800)), isTrue);
    });
  });

  group('Widget Accessibility, Responsive Overflow & Batch 3 UI Flows', () {
    testWidgets('CourseCard meets WCAG textContrastGuideline and avoids overflow at 2.0x text scale', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        final course = Course(
          id: 'c-a11y-1',
          name: '操作系统原理与实验',
          room: '致远楼 302',
          teacher: '李教授',
          day: 1,
          startPeriod: 1,
          duration: 2,
          activeWeeks: const [1, 2, 3, 4],
          colorValue: presetColors.first,
        );

        for (final isDark in [false, true]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: isDark
                  ? buildDarkTheme(defaultTerracottaSeed)
                  : buildLightTheme(defaultTerracottaSeed),
              home: MediaQuery(
                data: const MediaQueryData(
                  size: Size(360, 640),
                  textScaler: TextScaler.linear(2.0),
                ),
                child: Scaffold(
                  body: Center(
                    child: CourseCard(
                      course: course,
                      width: 110,
                      height: 128,
                      stackCount: 2,
                      onTap: () {},
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull);
          await expectLater(tester, meetsGuideline(textContrastGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        }
      } finally {
        semantics.dispose();
      }
    });

    testWidgets('AiPlanPreviewCard unlocks pending-date task checkbox after user picks a date', (tester) async {
      final taskOp = StagedTaskEventOp(
        id: 'task-op-1',
        resolutionKey: 'os',
        event: TaskEvent(
          id: 't-pending-date',
          semesterId: 'sem-1',
          kind: TaskEventKind.ddl,
          title: '实验报告一',
          dueAt: DateTime(2026, 10, 15, 23, 59),
        ),
        selected: false,
        validationWarning: '缺少明确截止日期，请手动确认',
      );
      final plan = AiActionPlan(
        workflowKind: AiWorkflowKind.noticeScheduleDdl,
        summary: '识别到 1 条待办',
        reply: '请确认截止日期',
        activeSemesterId: 'sem-1',
        activeSemesterName: '2026秋',
        taskEvents: [taskOp],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(defaultTerracottaSeed),
          home: Scaffold(
            body: SingleChildScrollView(
              child: AiPlanPreviewCard(
                plan: plan,
                commitStatus: AiChatCommitStatus.pending,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Initially invalid and unchecked.
      expect(taskOp.isValid, isFalse);
      expect(taskOp.selected, isFalse);
      expect(find.textContaining('缺少明确截止日期'), findsOneWidget);

      // Tap calendar button and confirm picked date.
      await tester.tap(find.byIcon(Icons.edit_calendar_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.text('16'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      expect(taskOp.validationWarning, isNull);
      expect(taskOp.isValid, isTrue);
      expect(taskOp.selected, isTrue);
      expect(taskOp.event.dueAt.day, 16);
    });

    testWidgets('QuizSessionPage grades Chinese judge answer, shows round summary, and replays wrong-only deck', (tester) async {
      final setup = (await tester.runAsync(() async {
        final env = await _openInMemoryDb();
        final semId = (await env.db.getSemesters()).first.id;
        final sub = Subject(
          id: 'sub-quiz-ui',
          semesterId: semId,
          name: '计算机网络',
          colorValue: 0xFF5C7C8A,
        );
        await env.db.upsertSubject(sub);

        final qJudge = QuizQuestion(
          id: 'q-judge-1',
          subjectId: sub.id,
          chapter: '传输层',
          kind: QuizQuestionKind.judge,
          stem: 'TCP 是面向连接的可靠传输协议。',
          options: const {'T': '正确', 'F': '错误'},
          answer: '正确', // Non-canonical Chinese value normalized by resolver
          explanation: 'TCP 通过三次握手建立连接。',
        );
        final qSingle = QuizQuestion(
          id: 'q-single-1',
          subjectId: sub.id,
          chapter: '应用层',
          kind: QuizQuestionKind.single,
          stem: 'HTTP 默认端口号是？',
          options: const {'A': '80', 'B': '22'},
          answer: 'A',
          explanation: 'HTTP 默认 80，SSH 默认 22。',
        );
        await env.db.insertQuizQuestions([qJudge, qSingle]);

        final ws = WorkspaceProvider(
          db: env.db,
          onScheduleTaskReminders: (_) async {},
        );
        ws.syncFromSchedule(semId, 1);
        await ws.refresh();
        await ws.loadSubjectDetail(sub.id);
        return (env: env, sub: sub, qJudge: qJudge, ws: ws);
      }))!;
      addTearDown(() async {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)),
        );
        setup.ws.dispose();
        await tester.runAsync(() => setup.env.raw.close());
      });

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: setup.ws,
          child: MaterialApp(
            theme: buildLightTheme(defaultTerracottaSeed),
            home: QuizSessionPage(
              subjectId: setup.sub.id,
              subjectName: setup.sub.name,
              initialQuestionId: setup.qJudge.id,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Question 1 (pinned judge): tap '正确' -> should be graded correct.
      expect(find.text('TCP 是面向连接的可靠传输协议。'), findsOneWidget);
      await tester.tap(find.text('正确'));
      await _pumpUntilFound(tester, find.text('回答正确'));
      expect(find.text('回答正确'), findsOneWidget);

      // Advance to Question 2 (single): intentionally pick wrong option '22'.
      await tester.tap(find.text('下一题'));
      await tester.pumpAndSettle();
      expect(find.text('HTTP 默认端口号是？'), findsOneWidget);
      await tester.tap(find.text('22'));
      await _pumpUntilFound(tester, find.textContaining('回答有误'));
      expect(find.textContaining('回答有误'), findsOneWidget);

      // Finish round -> Round Summary screen appears.
      await tester.tap(find.text('查看本轮结算'));
      await tester.pumpAndSettle();
      expect(find.text('本轮刷题完成'), findsOneWidget);
      expect(find.text('50%'), findsOneWidget);
      expect(find.text('仅复刷本轮错题 (1)'), findsOneWidget);

      // Tap wrong-only replay -> only missed single question appears in 1-card deck.
      await tester.tap(find.text('仅复刷本轮错题 (1)'));
      await tester.pumpAndSettle();
      expect(find.text('第 1 / 1 题'), findsOneWidget);
      expect(find.text('HTTP 默认端口号是？'), findsOneWidget);

      // Drain in-flight sqflite FFI lock-warning timers before ending FakeAsync test body.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 250)),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('NoteEditorPage 2.0 renders cleanly at 320dp + 2.0x scale, applies templates, and inserts Markdown formatting', (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(defaultTerracottaSeed),
          home: const MediaQuery(
            data: MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(2.0),
            ),
            child: NoteEditorPage(
              subjectId: 'sub-note-1',
              subjectName: '数据结构',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // Apply built-in student template '课堂速记'.
      await tester.ensureVisible(find.text('模板'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('模板'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('课堂速记'));
      await tester.pumpAndSettle();
      expect(find.textContaining('核心概念'), findsOneWidget);

      // Tap Markdown toolbar bold icon -> inserts **加粗重点** and updates stats footer.
      await tester.ensureVisible(find.byTooltip('加粗'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('加粗'));
      await tester.pumpAndSettle();
      expect(find.textContaining('**'), findsWidgets);
      expect(find.textContaining('分钟阅读'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'NoteEditorPage desktop opens existing note in Reading Mode, enters Focus Edit on demand, and returns to Reading Mode on save',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        CourseNote? savedNote;
        final existing = CourseNote(
          id: 'note-read-first-1',
          subjectId: 'sub-history',
          title: '重大历史转折会议与时间线速记',
          markdown: '# 纲要高频转折会议速查\n\n- **1935.1 遵义会议**：生死攸关的转折点。',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(defaultTerracottaSeed),
            home: NoteEditorPage(
              subjectId: 'sub-history',
              subjectName: '中国近现代史纲要',
              existing: existing,
              onSave: (note) async {
                savedNote = note;
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Existing note opens directly in Reading Mode (single rendered view, 0 TextFields).
        expect(find.text('速记阅读'), findsOneWidget);
        expect(find.text('重大历史转折会议与时间线速记'), findsOneWidget);
        expect(find.text('编辑 (Ctrl+E)'), findsOneWidget);
        expect(find.byType(TextField), findsNothing);

        // 2. Clicking '编辑 (Ctrl+E)' enters single-column Focus Edit (no duplicate side-by-side preview by default).
        await tester.tap(find.text('编辑 (Ctrl+E)'));
        await tester.pumpAndSettle();
        expect(find.text('编辑速记'), findsOneWidget);
        expect(find.text('分栏预览'), findsOneWidget);
        expect(find.byType(TextField), findsNWidgets(2));

        // 3. Edit markdown and save -> persists and returns smoothly to Reading Mode with updated text.
        await tester.enterText(
          find.byType(TextField).at(1),
          '# 纲要高频转折会议速查\n\n- **1978.12 十一届三中全会**：开启改革开放。',
        );
        await tester.pumpAndSettle();
        expect(find.text('未保存'), findsOneWidget);

        await tester.tap(find.text('保存 (Ctrl+S)'));
        await tester.pumpAndSettle();

        expect(savedNote, isNotNull);
        expect(savedNote!.markdown, contains('十一届三中全会'));
        expect(find.text('速记阅读'), findsOneWidget);
        expect(find.byType(TextField), findsNothing);
        expect(find.textContaining('十一届三中全会'), findsOneWidget);

        // Drain toast auto-dismiss timer cleanly.
        await tester.pump(const Duration(seconds: 4));
        await tester.pump(const Duration(milliseconds: 300));
      },
    );
  });
}

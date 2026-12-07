import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/settings/notification_section.dart';
import 'package:simple_schedule/pages/workspace/quiz_session_page.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/ai_gateway_service.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/desktop_reminder_scheduler.dart';
import 'package:simple_schedule/services/quiz_import_parser.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/widgets/ai_chat/ai_rich_block_view.dart';
import 'package:simple_schedule/widgets/desktop_command_palette.dart';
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
        await WorkspaceDatabaseSchema.createAiChatTablesV7(db);
        await WorkspaceDatabaseSchema.seedDefaultWorkspace(db);
      },
    ),
  );
  return (raw: raw, db: DatabaseService.withDatabase(raw));
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('DesktopReminderScheduler', () {
    test('fires due reminders once, respects grace window, and updates upcoming list', () async {
      var now = DateTime(2026, 12, 7, 10, 0);
      final fired = <String>[];
      final scheduler = DesktopReminderScheduler(
        nowProvider: () => now,
        graceWindow: const Duration(minutes: 5),
        dispatcher: (item) async {
          fired.add(item.key);
          return true;
        },
      );
      addTearDown(scheduler.dispose);

      scheduler.setCourseReminders([
        ScheduledReminderItem(
          key: 'course:stale',
          kind: ScheduledReminderKind.course,
          title: '过期课程提醒',
          body: '超过宽限期不应补发',
          fireAt: DateTime(2026, 12, 7, 9, 50), // 10 min ago -> stale
          payload: 'c-stale',
        ),
        ScheduledReminderItem(
          key: 'course:due',
          kind: ScheduledReminderKind.course,
          title: '操作系统原理 · 15分钟后上课',
          body: '厚德楼 A202',
          fireAt: DateTime(2026, 12, 7, 9, 58), // 2 min ago -> within grace
          payload: 'c-os',
        ),
      ]);
      scheduler.setTaskReminders([
        ScheduledReminderItem(
          key: 'task:future',
          kind: ScheduledReminderKind.ddl,
          title: 'DDL 提醒 · Lab 4',
          body: '23:59 截止',
          fireAt: DateTime(2026, 12, 7, 10, 30),
          payload: 'task:t-1',
        ),
      ]);

      expect(scheduler.upcomingReminders.map((e) => e.key), [
        'course:due',
        'task:future',
      ]);

      final firstRun = await scheduler.checkAndFireDueReminders();
      expect(firstRun, 1);
      expect(fired, ['course:due']);
      expect(scheduler.firedCount, 1);
      expect(scheduler.upcomingReminders.map((e) => e.key), ['task:future']);

      // Repeated tick at same time must not double-fire
      final secondRun = await scheduler.checkAndFireDueReminders();
      expect(secondRun, 0);
      expect(fired, ['course:due']);

      // Advance clock to task due time
      now = DateTime(2026, 12, 7, 10, 30);
      final thirdRun = await scheduler.checkAndFireDueReminders();
      expect(thirdRun, 1);
      expect(fired, ['course:due', 'task:future']);
      expect(scheduler.upcomingReminders, isEmpty);
    });

    test('pauses dispatching when disabled and supports cancelByPayload', () async {
      final now = DateTime(2026, 12, 7, 10, 0);
      final fired = <String>[];
      final scheduler = DesktopReminderScheduler(
        nowProvider: () => now,
        dispatcher: (item) async {
          fired.add(item.key);
          return true;
        },
      );
      addTearDown(scheduler.dispose);

      scheduler.setCourseReminders([
        ScheduledReminderItem(
          key: 'course:1',
          kind: ScheduledReminderKind.course,
          title: '计算机网络',
          body: '致远楼 301',
          fireAt: now,
          payload: 'c-net',
        ),
      ]);
      scheduler.setEnabled(false);
      expect(await scheduler.checkAndFireDueReminders(), 0);
      expect(fired, isEmpty);

      scheduler.cancelByPayload('c-net');
      scheduler.setEnabled(true);
      expect(await scheduler.checkAndFireDueReminders(), 0);
      expect(scheduler.upcomingReminders, isEmpty);
    });
  });

  group('QuizImportParser (JSON & TSV)', () {
    test('parses headerless flashcard and objective TSV with kind inference', () {
      const tsv = '''
# 注释行应忽略
进程与线程的区别？\t进程是资源分配单位，线程是调度单位\tOS核心概念\t第一章
TCP 三次握手第三次发送的是？\tC\tSYN\tSYN+ACK\tACK\tFIN\t第三次确认连接建立\t传输层
以下属于操作系统死锁必要条件的有？\tABCD\t互斥\t占有并等待\t非抢占\t循环等待\t四个必要条件\t死锁
''';

      final parsed = QuizImportParser.parseAuto(
        subjectId: 'sub-os',
        rawSource: tsv,
      );
      expect(parsed.length, 3);
      expect(parsed[0].kind, QuizQuestionKind.flashcard);
      expect(parsed[0].chapter, '第一章');
      expect(parsed[0].explanation, 'OS核心概念');

      expect(parsed[1].kind, QuizQuestionKind.single);
      expect(parsed[1].options.keys, containsAll(['A', 'B', 'C', 'D']));
      expect(parsed[1].answer, 'C');
      expect(parsed[1].chapter, '传输层');

      expect(parsed[2].kind, QuizQuestionKind.multi);
      expect(parsed[2].answer, 'ABCD');
    });

    test('parses header-driven TSV with BOM, Chinese headers, and quoted cells', () {
      const tsv = '\uFEFF章节\t题型\t题干\t选项A\t选项B\t答案\t解析\n'
          '导论\t判断\t"TCP 是面向连接的协议"\t正确\t错误\tA\t"TCP 提供可靠字节流"\n';

      final parsed = QuizImportParser.parseTsv(
        subjectId: 'sub-net',
        tsvSource: tsv,
      );
      expect(parsed.length, 1);
      expect(parsed.first.kind, QuizQuestionKind.judge);
      expect(parsed.first.stem, 'TCP 是面向连接的协议');
      expect(parsed.first.chapter, '导论');
      expect(parsed.first.explanation, 'TCP 提供可靠字节流');
    });

    test('rejects empty or oversized payloads', () {
      expect(
        () => QuizImportParser.parseAuto(subjectId: 's', rawSource: '   '),
        throwsFormatException,
      );
      final huge = 'a\tb\n' * 600000;
      expect(
        () => QuizImportParser.parseAuto(subjectId: 's', rawSource: huge),
        throwsFormatException,
      );
    });

    test('WorkspaceProvider.importQuizText persists TSV and exposes semesterQuestions', () async {
      final opened = await _openInMemoryDb();
      try {
        final ws = WorkspaceProvider(
          db: opened.db,
          onScheduleTaskReminders: (_) async {},
        );
        await ws.syncSemester('default', force: true);
        final subj = await ws.createSubject(name: '计算机网络');
        final count = await ws.importQuizText(
          subjectId: subj.id,
          rawSource: '什么是滑动窗口？\t用于流量控制和可靠传输\t重点\t传输层\n',
        );
        expect(count, 1);
        expect(ws.semesterQuestions.length, 1);
        expect(ws.semesterQuestions.first.stem, '什么是滑动窗口？');
        ws.dispose();
      } finally {
        await opened.raw.close();
      }
    });
  });

  group('DesktopCommandPalette & Settings UI', () {
    testWidgets('Ctrl+K searches note body snippets and semester quizzes and launches pinned QuizSessionPage', (tester) async {
      SharedPreferences.setMockInitialValues({});
      late ({Database raw, DatabaseService db}) opened;
      late ScheduleProvider schedule;
      late WorkspaceProvider workspace;
      late SettingsProvider settings;
      late String createdQuizId;

      await tester.runAsync(() async {
        opened = await _openInMemoryDb();
        schedule = ScheduleProvider(db: opened.db);
        await schedule.loadData();
        workspace = WorkspaceProvider(
          db: opened.db,
          onScheduleTaskReminders: (_) async {},
        );
        await workspace.syncSemester(schedule.activeSetId, force: true);
        final subj = await workspace.createSubject(name: '操作系统原理');
        await workspace.saveNote(
          CourseNote(
            subjectId: subj.id,
            title: '期中速记提纲',
            markdown: '# 内存管理\n多级页表配合 TLB 快表可大幅降低访存开销。',
          ),
        );
        await workspace.importQuizText(
          subjectId: subj.id,
          rawSource:
              '虚拟内存页面置换中 Belady 异常出现在哪种算法？\tA\tFIFO\tLRU\tOPT\tClock\tFIFO 可能出现异常\t内存管理\n',
        );
        createdQuizId = workspace.semesterQuestions.first.id;
        settings = SettingsProvider();
        await settings.init();
      });

      try {
        await tester.binding.setSurfaceSize(const Size(1024, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider.value(value: schedule),
              ChangeNotifierProvider.value(value: workspace),
              ChangeNotifierProvider.value(value: settings),
            ],
            child: MaterialApp(
              theme: buildLightTheme(const Color(0xFFC6613F)),
              home: Scaffold(
                body: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 560,
                      maxHeight: 480,
                    ),
                    child: DesktopCommandPalette(
                      onSelectTab: (_) {},
                      onSelectSubject: (_) {},
                      onOpenSettingsTab: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Search by note body keyword (not in note title!)
        await tester.enterText(find.byType(TextField), 'TLB');
        await tester.pumpAndSettle();
        expect(find.text('期中速记提纲'), findsOneWidget);
        expect(find.textContaining('正文：'), findsOneWidget);

        // 2. Search by quiz stem keyword across semester
        await tester.enterText(find.byType(TextField), 'Belady');
        await tester.pumpAndSettle();
        expect(find.textContaining('Belady'), findsWidgets);
        expect(find.text('课程题库'), findsOneWidget);

        // 3. Tap quiz result and verify QuizSessionPage launches with pinned question
        await tester.tap(find.textContaining('Belady').last);
        await tester.pumpAndSettle();
        expect(find.byType(QuizSessionPage), findsOneWidget);
        final page = tester.widget<QuizSessionPage>(
          find.byType(QuizSessionPage),
        );
        expect(page.initialQuestionId, createdQuizId);
        expect(find.textContaining('Belady'), findsOneWidget);
      } finally {
        schedule.dispose();
        workspace.dispose();
        settings.dispose();
        await tester.runAsync(opened.raw.close);
      }
    });

    testWidgets('NotificationSection renders cleanly at 380dp and 1.3x text scale', (tester) async {
      SharedPreferences.setMockInitialValues({});
      late SettingsProvider settings;
      await tester.runAsync(() async {
        settings = SettingsProvider();
        await settings.init();
      });

      await tester.binding.setSurfaceSize(const Size(380, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: settings,
          child: MaterialApp(
            theme: buildLightTheme(const Color(0xFFC6613F)),
            home: const MediaQuery(
              data: MediaQueryData(
                size: Size(380, 760),
                textScaler: TextScaler.linear(1.3),
              ),
              child: Scaffold(
                body: SingleChildScrollView(
                  padding: EdgeInsets.all(16),
                  child: NotificationSection(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('通知与提醒'), findsOneWidget);
      expect(find.text('课程与 DDL 提醒规则'), findsOneWidget);
      settings.dispose();
    });

    test('AiGatewayService auto-retries transient pre-header socket drop once before failing', () async {
      var attempts = 0;
      final mockClient = MockClient((request) async {
        attempts++;
        if (attempts == 1) {
          throw http.ClientException(
            'Connection closed before full header was received',
          );
        }
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {'role': 'assistant', 'content': '重试后恢复成功'},
                'finish_reason': 'stop',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.example.com/v1/chat/completions',
          apiKey: 'test-key',
          modelName: 'test-model',
        ),
        client: mockClient,
      );

      final result = await gateway.completeAgentTurn(
        messages: const [AiChatTurn(role: 'user', content: '你好')],
      );
      expect(attempts, 2);
      expect(result.content, '重试后恢复成功');
    });

    testWidgets('AiRichBlockView schedule_list resolves explicit week parameter cleanly', (tester) async {
      SharedPreferences.setMockInitialValues({});
      late ({Database raw, DatabaseService db}) opened;
      late ScheduleProvider schedule;

      await tester.runAsync(() async {
        opened = await _openInMemoryDb();
        schedule = ScheduleProvider(db: opened.db);
        await schedule.loadData();
        await schedule.addCourse(
          Course(
            id: 'c-w16',
            name: '第16周专属研讨课',
            room: '致知楼 A501',
            teacher: '张教授',
            day: 3,
            startPeriod: 1,
            duration: 2,
            activeWeeks: const [16],
          ),
        );
      });

      try {
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: schedule,
            child: MaterialApp(
              theme: buildLightTheme(const Color(0xFFC6613F)),
              home: const Scaffold(
                body: SingleChildScrollView(
                  child: AiRichBlockView(
                    rawJson:
                        '{"type":"schedule_list","title":"第16周课程","scope":"week","week":16}',
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('第16周课程'), findsOneWidget);
        expect(find.text('第16周专属研讨课'), findsOneWidget);
        expect(find.textContaining('周三'), findsOneWidget);
      } finally {
        schedule.dispose();
        await tester.runAsync(opened.raw.close);
      }
    });
  });
}

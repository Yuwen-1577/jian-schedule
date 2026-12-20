import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/ai/ai_chat_models.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/providers/ai_chat_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/document_extract_service.dart';
import 'package:simple_schedule/services/ics_export_service.dart';
import 'package:simple_schedule/services/quiz_import_parser.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/services/server_health_service.dart';
import 'package:simple_schedule/services/wakeup_bin_parser.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _CountingGateway implements AiGateway {
  _CountingGateway(this.reply);

  final String reply;
  int callCount = 0;

  @override
  Future<String> complete({
    required String systemPrompt,
    required String userPrompt,
    List<int>? imageBytes,
    String? imageMimeType,
    List<AiImagePayload>? extraImages,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
  }) async {
    callCount++;
    onDelta?.call(reply);
    return reply;
  }
}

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

Uint8List _buildZip(Map<String, String> textEntries) {
  final archive = Archive();
  textEntries.forEach((name, body) {
    final data = utf8.encode(body);
    archive.addFile(ArchiveFile(name, data.length, data));
  });
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('IcsExportService (RFC 5545)', () {
    test('escapes reserved characters and folds multi-byte UTF-8 lines <= 75 octets', () {
      expect(
        IcsExportService.escapeText('高数; 微积分, 重点\\复习\r\n第二行\n第三行'),
        '高数\\; 微积分\\, 重点\\\\复习\\n第二行\\n第三行',
      );

      const longLine =
          'SUMMARY:高等数学与线性代数综合强化专题复习研讨课（含历年真题精讲与模拟演练冲刺班）';
      final folded = IcsExportService.foldLine(longLine);
      expect(folded.contains('\r\n '), isTrue);

      final segments = folded.split('\r\n');
      for (final seg in segments) {
        expect(utf8.encode(seg).length, lessThanOrEqualTo(75));
      }

      // Unfolding RFC 5545 continuation lines must exactly restore the original string.
      final unfolded = folded.replaceAll('\r\n ', '');
      expect(unfolded, longLine);
    });

    test('expands activeWeeks into exact Gregorian VEVENTs with VALARM and tasks', () {
      final courseWithAlarm = Course(
        id: 'course-math-1',
        name: '高等数学, A',
        room: '致远楼; 301',
        teacher: '张教授',
        day: 2, // 周二
        startPeriod: 1,
        duration: 2,
        activeWeeks: const [1, 3],
        colorValue: 0xFFC6613F,
        note: '携带计算器',
        reminderMinutesBefore: 15,
      );
      final courseSilent = Course(
        id: 'course-pe',
        name: '大学体育',
        room: '操场',
        day: 4, // 周四
        startPeriod: 3,
        duration: 2,
        activeWeeks: const [2],
        colorValue: 0xFF6B8E78,
        reminderMinutesBefore: 0,
      );
      final slots = [
        TimeSlot(period: 1, startTime: '08:00', endTime: '08:45'),
        TimeSlot(period: 2, startTime: '08:55', endTime: '09:40'),
        TimeSlot(period: 3, startTime: '10:00', endTime: '10:45'),
        TimeSlot(period: 4, startTime: '10:55', endTime: '11:40'),
      ];
      final ddlTask = TaskEvent(
        id: 'task-ddl-1',
        semesterId: 'sem-1',
        subjectId: 'sub-1',
        kind: TaskEventKind.ddl,
        title: '高数第三次作业',
        dueAt: DateTime(2026, 9, 12, 23, 0),
        reminderMinutesBefore: 60,
      );
      final examTask = TaskEvent(
        id: 'task-exam-1',
        semesterId: 'sem-1',
        subjectId: 'sub-1',
        kind: TaskEventKind.exam,
        title: '期中测验',
        dueAt: DateTime(2026, 10, 20, 9, 0),
        location: '教一 202',
        reminderMinutesBefore: 30,
      );
      final doneTask = TaskEvent(
        id: 'task-done-1',
        semesterId: 'sem-1',
        kind: TaskEventKind.ddl,
        title: '已完成预习',
        dueAt: DateTime(2026, 9, 8, 20, 0),
        isDone: true,
      );

      final ics = IcsExportService.generateIcs(
        calendarName: '2026秋',
        semesterStart: DateTime(2026, 9, 7), // Monday
        courses: [courseWithAlarm, courseSilent],
        timeSlots: slots,
        tasks: [ddlTask, examTask, doneTask],
        subjectNamesById: const {'sub-1': '高等数学'},
        dtStampUtc: DateTime.utc(2026, 9, 1, 12, 0, 0),
      );

      expect(ics.endsWith('\r\n'), isTrue);
      // Every newline in RFC 5545 must be CRLF (no bare LF).
      expect(ics.replaceAll('\r\n', '').contains('\n'), isFalse);

      final unfolded = ics.replaceAll('\r\n ', '');
      expect(unfolded, contains('BEGIN:VCALENDAR'));
      expect(unfolded, contains('PRODID:-//SimpleSchedule//V3//CN'));
      expect(unfolded, contains('END:VCALENDAR'));

      // Week 1 Tue = 2026-09-08, Week 3 Tue = 2026-09-22
      expect(unfolded, contains('UID:course-course-math-1-w1@simpleschedule.app'));
      expect(unfolded, contains('DTSTART:20260908T080000'));
      expect(unfolded, contains('DTEND:20260908T094000'));
      expect(unfolded, contains('UID:course-course-math-1-w3@simpleschedule.app'));
      expect(unfolded, contains('DTSTART:20260922T080000'));
      expect(unfolded, contains('SUMMARY:高等数学\\, A'));
      expect(unfolded, contains('LOCATION:致远楼\\; 301'));
      expect(unfolded, contains('TRIGGER:-PT15M'));

      // Silent course (reminderMinutesBefore == 0) produces VEVENT but no VALARM for itself.
      expect(unfolded, contains('UID:course-course-pe-w2@simpleschedule.app'));
      expect(unfolded, contains('DTSTART:20260917T100000'));
      final valarmCount = RegExp(r'BEGIN:VALARM').allMatches(unfolded).length;
      // 2 course weeks (math w1 + w3) + 1 DDL + 1 exam = 4 VALARMs
      expect(valarmCount, 4);

      // DDL is 30m ending at dueAt; Exam is 2h starting at dueAt; doneTask excluded.
      expect(unfolded, contains('SUMMARY:[DDL] 高数第三次作业'));
      expect(unfolded, contains('DTSTART:20260912T223000'));
      expect(unfolded, contains('DTEND:20260912T230000'));
      expect(unfolded, contains('SUMMARY:[考试] 期中测验'));
      expect(unfolded, contains('DTSTART:20261020T090000'));
      expect(unfolded, contains('DTEND:20261020T110000'));
      expect(unfolded, contains('LOCATION:教一 202'));
      expect(unfolded, isNot(contains('已完成预习')));
    });
  });

  group('ServerHealthService', () {
    test('probes all 3 endpoints, forwards apikey, and reports healthy summary', () async {
      final seenHeaders = <String, Map<String, String>>{};
      final client = MockClient((request) async {
        seenHeaders[request.url.path] = request.headers;
        switch (request.url.path) {
          case '/health':
            return http.Response('{"status":"ok","version":"3.0"}', 200);
          case '/auth/v1/health':
            return http.Response('{"status":"healthy","version":"v2"}', 200);
          case '/functions/v1/ai-proxy/health':
            return http.Response('{"status":"ready"}', 200);
          default:
            return http.Response('not found', 404);
        }
      });

      final service = ServerHealthService(client: client);
      final report = await service.probe(
        supabaseUrl: 'https://api.example.edu/',
        supabaseAnonKey: 'anon-test-key',
      );

      expect(report.baseUrl, 'https://api.example.edu');
      expect(report.allHealthy, isTrue);
      expect(report.healthyCount, 3);
      expect(report.checks.length, 3);
      expect(seenHeaders['/auth/v1/health']?['apikey'], 'anon-test-key');
      expect(
        seenHeaders['/functions/v1/ai-proxy/health']?['apikey'],
        'anon-test-key',
      );
      expect(report.checks[0].detail, contains('ok 3.0'));
      expect(report.checks[2].hint, isNull);
    });

    test('reports degraded status, timeouts, and socket failures without throwing', () async {
      final client = MockClient((request) async {
        if (request.url.path == '/health') {
          return http.Response('not found', 404);
        }
        if (request.url.path == '/auth/v1/health') {
          throw const SocketException('DNS lookup failed');
        }
        throw TimeoutException('timed out');
      });

      final service = ServerHealthService(
        client: client,
        timeout: const Duration(milliseconds: 50),
      );
      final report = await service.probe(supabaseUrl: 'https://api.example.edu');

      expect(report.allHealthy, isFalse);
      expect(report.healthyCount, 0);
      expect(report.checks[0].statusCode, 404);
      expect(report.checks[0].hint, isNotNull);
      expect(report.checks[1].detail, contains('网络不可达'));
      expect(report.checks[2].detail, contains('连接超时'));
    });

    test('rejects empty or insecure remote HTTP URLs', () async {
      final service = ServerHealthService();
      await expectLater(
        () => service.probe(supabaseUrl: '   '),
        throwsFormatException,
      );
      await expectLater(
        () => service.probe(supabaseUrl: 'http://insecure.example.com'),
        throwsA(isA<Exception>()),
      );
    });
  });

  group('Batch 1 Parsers — WakeUp .bin & .xlsx Sparse Columns', () {
    test('WakeupBinParser treats standard WakeUp step as period duration and type as odd/even weeks', () {
      final wakeupBin = [
        jsonEncode({'courseLen': 45, 'id': 1, 'name': '默认', 'sameBreakLen': false}),
        jsonEncode([
          {'node': 1, 'startTime': '08:00', 'endTime': '08:45'},
          {'node': 2, 'startTime': '08:55', 'endTime': '09:40'},
          {'node': 3, 'startTime': '10:00', 'endTime': '10:45'},
        ]),
        jsonEncode({
          'id': 1,
          'tableName': '2026春季课表',
          'startDate': '2026-03-02',
          'maxWeek': 8,
        }),
        jsonEncode([
          {'id': 10, 'courseName': '编译原理实验', 'color': '#C6613F'},
          {'id': 11, 'courseName': '计算机网络', 'color': '#5C7C8A'},
        ]),
        jsonEncode([
          {
            'id': 10,
            'day': 1,
            'startNode': 1,
            'step': 3, // 3 consecutive periods (NOT week stride!)
            'startWeek': 1,
            'endWeek': 6,
            'type': 1, // odd weeks: 1, 3, 5
            'room': '实验楼 401',
            'teacher': '王老师',
          },
          {
            'id': 11,
            'day': 3,
            'startNode': 2,
            'step': 2,
            'startWeek': 1,
            'endWeek': 6,
            'type': 2, // even weeks: 2, 4, 6
            'room': '教二 105',
          },
        ]),
      ].join('\n');

      final result = WakeupBinParser.parseText(wakeupBin);
      expect(result.slots.length, 2);

      final oddSlot = result.slots.firstWhere((s) => s.day == 1);
      expect(oddSlot.duration, 3);
      expect(oddSlot.activeWeeks, [1, 3, 5]);

      final evenSlot = result.slots.firstWhere((s) => s.day == 3);
      expect(evenSlot.duration, 2);
      expect(evenSlot.activeWeeks, [2, 4, 6]);
    });

    test('DocumentExtractService.extractXlsxText preserves sparse column coordinates (r="C1", r="E1")', () {
      const sharedStringsXml = '''<?xml version="1.0" encoding="UTF-8"?>
<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <si><t>周一</t></si>
  <si><t>周三</t></si>
  <si><t>周五</t></si>
  <si><t>高等数学</t></si>
  <si><t>线性代数</t></si>
</sst>''';

      const sheet1Xml = '''<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetData>
    <row r="1">
      <c r="A1" t="s"><v>0</v></c>
      <c r="C1" t="s"><v>1</v></c>
      <c r="E1" t="s"><v>2</v></c>
    </row>
    <row r="2">
      <c r="A2" t="s"><v>3</v></c>
      <c r="E2" t="s"><v>4</v></c>
    </row>
  </sheetData>
</worksheet>''';

      final bytes = _buildZip({
        'xl/sharedStrings.xml': sharedStringsXml,
        'xl/worksheets/sheet1.xml': sheet1Xml,
      });

      final (markdown, sheetCount) = DocumentExtractService.extractXlsxText(bytes);
      expect(sheetCount, 1);
      // Column C (index 2) and Column E (index 4) must remain separated by empty B and D columns.
      expect(markdown, contains('| 周一 |  | 周三 |  | 周五 |'));
      expect(markdown, contains('| 高等数学 |  |  |  | 线性代数 |'));
    });
  });

  group('Batch 3 Core Regressions — Quiz, Plan Disambiguation & AI Harness', () {
    test('QuizImportParser normalizes judge answers across Chinese/English/symbol variants', () {
      expect(QuizImportParser.normalizeJudgeAnswer('TRUE'), 'T');
      expect(QuizImportParser.normalizeJudgeAnswer('正确'), 'T');
      expect(QuizImportParser.normalizeJudgeAnswer('对'), 'T');
      expect(QuizImportParser.normalizeJudgeAnswer('√'), 'T');
      expect(QuizImportParser.normalizeJudgeAnswer('FALSE'), 'F');
      expect(QuizImportParser.normalizeJudgeAnswer('错误'), 'F');
      expect(QuizImportParser.normalizeJudgeAnswer('错'), 'F');
      expect(QuizImportParser.normalizeJudgeAnswer('×'), 'F');

      final imported = QuizImportParser.parseJson(
        subjectId: 'sub-os',
        jsonSource: jsonEncode([
          {
            'kind': 'judge',
            'stem': '进程是操作系统进行资源分配的基本单位。',
            'answer': '正确',
          },
          {
            'kind': 'judge',
            'stem': '死锁一旦发生，只能重启硬件恢复。',
            'options': {'A': '正确', 'B': '错误'},
            'answer': 'FALSE',
          },
        ]),
      );

      expect(imported.length, 2);
      expect(imported[0].options, {'T': '正确', 'F': '错误'});
      expect(imported[0].answer, 'T');
      expect(QuizImportParser.resolveObjectiveExpectedKeys(imported[0]), {'T'});

      // Custom A/B options with semantic FALSE answer must resolve to key 'B'.
      expect(imported[1].answer, 'B');
      expect(QuizImportParser.resolveObjectiveExpectedKeys(imported[1]), {'B'});
    });

    test('AiActionPlan.resolveSubjectTarget clears stale splitOriginalSlotId when switching target subject', () {
      final plan = AiActionPlan(
        workflowKind: AiWorkflowKind.noticeScheduleDdl,
        summary: '调课',
        reply: '已生成调课预览',
        activeSemesterId: 'sem-1',
        activeSemesterName: '2026秋',
        subjectResolutions: [
          AiSubjectResolution(
            key: 'math',
            proposedName: '高等数学',
            proposedColorValue: 0xFFC6613F,
            assignedSubjectId: 'sub-old',
            matchedSubjectId: 'sub-old',
            matchedSubjectName: '高等数学(一)',
            createNew: false,
            isAmbiguous: true,
          ),
        ],
        scheduleSlots: [
          StagedScheduleSlotOp(
            id: 'op-1',
            slotId: 'new-slot-1',
            resolutionKey: 'math',
            subjectId: 'sub-old',
            subjectName: '高等数学(一)',
            day: 3,
            startPeriod: 5,
            duration: 2,
            activeWeeks: const [8],
            isReschedule: true,
            beforeSummary: '原周一下午',
            splitOriginalSlotId: 'old-slot-99',
            splitRemainingWeeks: const [1, 2, 3, 4, 5, 6, 7],
          ),
        ],
      );

      plan.resolveSubjectTarget(
        'math',
        existingCandidate: const AiSubjectCandidate(
          subjectId: 'sub-other',
          name: '高等数学(二)',
          colorValue: 0xFF5C7C8A,
          score: 0.9,
        ),
        newUuidIfCreate: 'unused-uuid',
      );

      final slot = plan.scheduleSlots.single;
      expect(slot.subjectId, 'sub-other');
      expect(slot.subjectName, '高等数学(二)');
      expect(slot.splitOriginalSlotId, isNull);
      expect(slot.splitRemainingWeeks, isNull);
      expect(slot.beforeSummary, isNull);
    });

    test('AiChatProvider enforces P1-20 consent on compactNow, preserves activeConversation during search, and stores session undo', () async {
      SharedPreferences.setMockInitialValues({});
      final env = await _openInMemoryDb();
      addTearDown(() => env.raw.close());

      final settings = SettingsProvider();
      await settings.init();
      // Configure custom API key WITHOUT granting P1-20 privacy consent.
      await settings.setAiRouteMode(AiRouteMode.customApiKey);
      await settings.setOcrApiUrl('https://api.deepseek.com/v1');
      await settings.setOcrApiKey('sk-test-no-consent');
      await settings.setOcrModelName('deepseek-chat');
      expect(settings.hasAiDataConsentFor(AiRouteMode.customApiKey), isFalse);

      final gateway = _CountingGateway('远端压缩摘要');
      final chat = AiChatProvider(db: env.db, gatewayOverride: gateway);
      addTearDown(chat.dispose);
      await chat.init();

      // Seed 3 turns directly in the ledger so manual compaction is eligible.
      final conv = AiChatConversation(id: 'conv-compact-1', title: '操作系统复习');
      await env.db.upsertAiConversation(conv);
      for (var i = 1; i <= 3; i++) {
        await env.db.upsertAiMessage(
          AiChatMessage(
            id: 'u-$i',
            conversationId: conv.id,
            role: 'user',
            content: '第 $i 轮提问：请讲解操作系统进程调度算法与时间片轮转差异。',
          ),
        );
        await env.db.upsertAiMessage(
          AiChatMessage(
            id: 'a-$i',
            conversationId: conv.id,
            role: 'assistant',
            content: '第 $i 轮回复：时间片轮转适合分时系统，多级反馈队列兼顾响应与吞吐。',
          ),
        );
      }

      await chat.loadConversations();
      await chat.selectConversation(conv.id);

      // P1-20: compactNow with consentGranted=false must degrade to local compaction (0 external calls).
      final compaction = await chat.compactNow(
        settings: settings,
        gateway: gateway,
        consentGranted: false,
      );
      expect(compaction, isNotNull);
      expect(gateway.callCount, 0);

      // Sidebar search that matches nothing must NOT null out activeConversation.
      await chat.setSearchQuery('绝对不存在的关键词_XYZ_999');
      expect(chat.conversations, isEmpty);
      expect(chat.activeConversation, isNotNull);
      expect(chat.activeConversation!.id, conv.id);

      // Session-level per-message undo map persists across widget rebuilds/navigation.
      const snapshot = AiUndoSnapshot(
        summaryLabel: '写入 1 条待办',
        createdTaskIds: ['t-1'],
      );
      chat.recordMessageUndo('a-3', snapshot);
      expect(chat.undoSnapshotForMessage('a-3'), same(snapshot));
      expect(chat.findMessageIdForUndoSnapshot(snapshot), 'a-3');
      chat.clearMessageUndo('a-3');
      expect(chat.undoSnapshotForMessage('a-3'), isNull);
    });

    test('WorkspaceProvider saves, updates, and soft-deletes quiz questions cleanly', () async {
      final env = await _openInMemoryDb();
      addTearDown(() => env.raw.close());

      final semesters = await env.db.getSemesters();
      final semId = semesters.first.id;
      final sub = Subject(
        id: 'sub-quiz-crud',
        semesterId: semId,
        name: '数据结构',
        colorValue: 0xFFC6613F,
      );
      await env.db.upsertSubject(sub);

      final ws = WorkspaceProvider(
        db: env.db,
        onScheduleTaskReminders: (_) async {},
      );
      addTearDown(ws.dispose);
      ws.syncFromSchedule(semId, 1);
      await ws.refresh();

      final q1 = QuizQuestion(
        id: 'q-crud-1',
        subjectId: sub.id,
        chapter: '树与二叉树',
        kind: QuizQuestionKind.single,
        stem: '二叉树的先序遍历顺序是？',
        options: const {'A': '根左右', 'B': '左根右'},
        answer: 'A',
        explanation: '先访问根节点。',
      );
      await ws.saveQuizQuestion(q1);
      expect(ws.questionsForSubject(sub.id).length, 1);
      expect(ws.questionsForSubject(sub.id).single.stem, '二叉树的先序遍历顺序是？');

      // Update existing question in place via upsertQuizQuestion.
      await ws.saveQuizQuestion(
        q1.copyWith(stem: '二叉树的先序遍历顺序是？（已修订）', explanation: '根-左-右'),
      );
      expect(ws.questionsForSubject(sub.id).length, 1);
      expect(
        ws.questionsForSubject(sub.id).single.stem,
        '二叉树的先序遍历顺序是？（已修订）',
      );

      // Soft-delete removes it from active subject deck.
      await ws.deleteQuizQuestion(sub.id, q1.id);
      expect(ws.questionsForSubject(sub.id), isEmpty);
    });
  });
}

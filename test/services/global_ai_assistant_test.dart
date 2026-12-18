import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/home_page.dart';
import 'package:simple_schedule/providers/cloud_sync_provider.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/ai_gateway_service.dart';
import 'package:simple_schedule/services/ai_orchestrator_service.dart';
import 'package:simple_schedule/services/ai_target_resolver.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/document_extract_service.dart';
import 'package:simple_schedule/services/notification_service.dart';
import 'package:simple_schedule/services/secure_credential_storage.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:simple_schedule/widgets/ai_assistant_sheet.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

class _StubScheduleProvider extends ScheduleProvider {
  @override
  bool get initialized => true;

  @override
  String get activeSetId => defaultSetId;

  @override
  List<Course> get courses => const [];

  @override
  Future<void> loadData() async {
    notifyListeners();
  }
}

class _FakeAiGateway implements AiGateway {
  _FakeAiGateway(this.responses);

  final List<String> responses;
  final List<String> capturedUserPrompts = [];
  int _index = 0;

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
    if (cancelToken?.isCancelled ?? false) {
      throw const AiCancelledException();
    }
    capturedUserPrompts.add(userPrompt);
    final res = responses[_index.clamp(0, responses.length - 1)];
    _index++;
    onDelta?.call(res);
    return res;
  }
}

Uint8List _zipEntries(Map<String, String> files) {
  final archive = Archive();
  for (final entry in files.entries) {
    final data = utf8.encode(entry.value);
    archive.addFile(ArchiveFile(entry.key, data.length, data));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Future<DatabaseService> _createInMemoryDb() async {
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
  addTearDown(raw.close);
  return DatabaseService.withDatabase(raw);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('DocumentExtractService', () {
    test('extracts .docx paragraphs and Markdown tables', () async {
      final docxBytes = _zipEntries({
        'word/document.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
  <w:body>
    <w:p>
      <w:pPr><w:pStyle w:val="Heading1"/></w:pPr>
      <w:r><w:t>计算机网络教学大纲</w:t></w:r>
    </w:p>
    <w:p>
      <w:r><w:t>考核方式：期末闭卷 60% + 实验 40%</w:t></w:r>
    </w:p>
    <w:tbl>
      <w:tr>
        <w:tc><w:p><w:r><w:t>周次</w:t></w:r></w:p></w:tc>
        <w:tc><w:p><w:r><w:t>任务</w:t></w:r></w:p></w:tc>
      </w:tr>
      <w:tr>
        <w:tc><w:p><w:r><w:t>第8周</w:t></w:r></w:p></w:tc>
        <w:tc><w:p><w:r><w:t>TCP抓包实验</w:t></w:r></w:p></w:tc>
      </w:tr>
    </w:tbl>
  </w:body>
</w:document>
''',
      });

      final att = await DocumentExtractService.extractFromBytes(
        bytes: docxBytes,
        fileName: '计算机网络大纲.docx',
      );
      expect(att.hasError, isFalse);
      expect(att.extractedText, contains('# 计算机网络教学大纲'));
      expect(att.extractedText, contains('| 周次 | 任务 |'));
      expect(att.extractedText, contains('TCP抓包实验'));
    });

    test('extracts .pptx slides in numeric order with speaker notes', () async {
      final pptxBytes = _zipEntries({
        'ppt/slides/slide10.xml':
            '<p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><a:p><a:t>第十页总结</a:t></a:p></p:sld>',
        'ppt/slides/slide2.xml':
            '<p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><a:p><a:t>第二页进程调度</a:t></a:p></p:sld>',
        'ppt/notesSlides/notesSlide2.xml':
            '<p:notes xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><a:p><a:t>必考时间片轮转</a:t></a:p></p:notes>',
      });

      final att = await DocumentExtractService.extractFromBytes(
        bytes: pptxBytes,
        fileName: '第4章_操作系统.pptx',
      );
      expect(att.hasError, isFalse);
      expect(att.pageCount, 2);
      expect(
        att.extractedText.indexOf('第二页进程调度'),
        lessThan(att.extractedText.indexOf('第十页总结')),
      );
      expect(att.extractedText, contains('讲者备注：必考时间片轮转'));
    });

    test('extracts .xlsx sharedStrings and worksheet cells', () async {
      final xlsxBytes = _zipEntries({
        'xl/sharedStrings.xml':
            '<sst><si><t>课程名称</t></si><si><t>操作系统原理</t></si></sst>',
        'xl/worksheets/sheet1.xml':
            '<worksheet><sheetData>'
            '<row><c t="s"><v>0</v></c><c><v>1</v></c></row>'
            '<row><c t="s"><v>1</v></c><c><v>3</v></c></row>'
            '</sheetData></worksheet>',
      });

      final att = await DocumentExtractService.extractFromBytes(
        bytes: xlsxBytes,
        fileName: '课表.xlsx',
      );
      expect(att.hasError, isFalse);
      expect(att.extractedText, contains('课程名称'));
      expect(att.extractedText, contains('操作系统原理'));
    });

    test('extracts text from real PDF and rejects unsupported .xls', () async {
      final doc = PdfDocument();
      final page = doc.pages.add();
      page.graphics.drawString(
        'Course Syllabus: Algorithms Midterm Week 8 Grading 60% Final Exam and Lab Assignments',
        PdfStandardFont(PdfFontFamily.helvetica, 14),
      );
      final pdfBytes = Uint8List.fromList(await doc.save());
      doc.dispose();

      final pdfAtt = await DocumentExtractService.extractFromBytes(
        bytes: pdfBytes,
        fileName: 'algorithms_syllabus.pdf',
      );
      expect(pdfAtt.hasError, isFalse);
      expect(pdfAtt.pageCount, 1);
      expect(pdfAtt.extractedText, contains('Algorithms Midterm Week 8'));

      final xlsAtt = await DocumentExtractService.extractFromBytes(
        bytes: Uint8List.fromList([1, 2, 3]),
        fileName: 'old_schedule.xls',
      );
      expect(xlsAtt.hasError, isTrue);
      expect(xlsAtt.errorMessage, contains('.xlsx'));
    });

    test('budgetDocumentText preserves high-signal syllabus segments', () {
      final filler = List.filled(400, '这是一段普通的背景介绍文字。').join('\n');
      const important = '# 考核与作业安排\n期中考试第8周周五，期末成绩占比60%，实验三截止DDL为11月20日。';
      final combined = '# 课程简介\n软件工程实践。\n\n$filler\n\n$important';

      final budgeted = DocumentExtractService.budgetDocumentText(
        combined,
        maxChars: 1200,
      );
      expect(budgeted.wasTruncated, isTrue);
      expect(budgeted.text, contains('课程简介'));
      expect(budgeted.text, contains('实验三截止DDL'));
    });
  });

  group('UnifiedAiGateway streaming, cancellation & quota', () {
    test('streams SSE deltas in customApiKey mode', () async {
      final sseBody = [
        'data: {"choices":[{"delta":{"content":"{\\"summary\\":"}}]}\n',
        'data: {"choices":[{"delta":{"content":"\\"OK\\"}"}}]}\n',
        'data: [DONE]\n',
      ].join('\n');

      final client = MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          Stream.value(utf8.encode(sseBody)),
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.deepseek.com',
          apiKey: 'test-key-demo',
          modelName: 'deepseek-chat',
        ),
        client: client,
      );

      final chunks = <String>[];
      final out = await gateway.complete(
        systemPrompt: 'sys',
        userPrompt: 'usr',
        onDelta: chunks.add,
      );
      expect(out, '{"summary":"OK"}');
      expect(chunks.length, 2);
    });

    test('captures dailyQuota and remainingQuota from serverManaged proxy', () async {
      AiQuotaStore.instance.clear();
      final client = MockClient((req) async {
        return http.Response(
          jsonEncode({
            'content': '正常',
            'dailyQuota': 20,
            'remainingQuota': 17,
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.serverManaged,
          supabaseUrl: 'https://demo.supabase.co',
          supabaseAnonKey: 'anon-demo',
          userAccessToken: 'jwt-demo',
        ),
        client: client,
      );

      final res = await gateway.complete(systemPrompt: 's', userPrompt: 'u');
      expect(res, '正常');
      expect(AiQuotaStore.instance.quota.value?.dailyQuota, 20);
      expect(AiQuotaStore.instance.quota.value?.remainingQuota, 17);
    });

    test('respects AiCancelToken immediately', () async {
      final token = AiCancelToken()..cancel();
      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.deepseek.com',
          apiKey: 'test-key-demo',
          modelName: 'deepseek-chat',
        ),
      );
      expect(
        () => gateway.complete(
          systemPrompt: 's',
          userPrompt: 'u',
          cancelToken: token,
        ),
        throwsA(isA<AiCancelledException>()),
      );
    });
  });

  group('AiTargetResolver, Orchestrator & Atomic DB Commit/Undo', () {
    test('matches Chinese abbreviations, flags ties, duplicates and conflicts', () {
      final existingSubjects = [
        Subject(
          id: 'sub-net',
          semesterId: defaultSetId,
          name: '计算机网络',
          colorValue: presetColors[0],
        ),
        Subject(
          id: 'sub-math-1',
          semesterId: defaultSetId,
          name: '高等数学(一)',
          colorValue: presetColors[1],
        ),
        Subject(
          id: 'sub-math-2',
          semesterId: defaultSetId,
          name: '高等数学(二)',
          colorValue: presetColors[2],
        ),
      ];

      final netRes = AiTargetResolver.resolveSubject(
        key: '计网',
        proposedName: '计网',
        existingSubjects: existingSubjects,
        fallbackColorValue: presetColors[3],
      );
      expect(netRes.createNew, isFalse);
      expect(netRes.matchedSubjectId, 'sub-net');
      expect(netRes.isAmbiguous, isFalse);

      final mathTie = AiTargetResolver.resolveSubject(
        key: '高数',
        proposedName: '高数',
        existingSubjects: existingSubjects,
        fallbackColorValue: presetColors[3],
      );
      expect(mathTie.isAmbiguous, isTrue);
      expect(mathTie.needsDisambiguation, isTrue);
      expect(mathTie.candidates.length, 2);

      final due = DateTime(2026, 11, 20, 23, 59);
      final plan = AiActionPlan(
        workflowKind: AiWorkflowKind.noticeScheduleDdl,
        summary: '校验测试',
        activeSemesterId: defaultSetId,
        activeSemesterName: '测试学期',
        scheduleSlots: [
          StagedScheduleSlotOp(
            id: 'op-s1',
            slotId: 'slot-new-1',
            resolutionKey: '计网',
            subjectId: 'sub-net',
            subjectName: '计算机网络',
            day: 1,
            startPeriod: 1,
            duration: 2,
            room: '博学楼 108',
            activeWeeks: [1, 2, 3],
          ),
          StagedScheduleSlotOp(
            id: 'op-s-bad',
            slotId: 'slot-bad',
            resolutionKey: '计网',
            subjectId: 'sub-net',
            subjectName: '计算机网络',
            day: 9,
            startPeriod: 20,
            duration: 2,
            activeWeeks: [1],
          ),
        ],
        taskEvents: [
          StagedTaskEventOp(
            id: 'op-t1',
            event: TaskEvent(
              id: 'task-new-1',
              semesterId: defaultSetId,
              subjectId: 'sub-net',
              title: 'Wireshark 抓包实验报告',
              dueAt: due,
            ),
          ),
        ],
      );

      AiTargetResolver.validateAndAnnotatePlan(
        plan: plan,
        existingCourses: [
          Course(
            id: 'existing-slot',
            name: '数据结构',
            day: 1,
            startPeriod: 1,
            duration: 2,
            activeWeeks: [2, 3, 4],
            colorValue: presetColors[0],
          ),
        ],
        existingTasks: [
          TaskEvent(
            id: 'existing-task',
            semesterId: defaultSetId,
            subjectId: 'sub-net',
            title: 'Wireshark 抓包实验报告',
            dueAt: due.add(const Duration(hours: 2)),
          ),
        ],
        maxPeriod: 12,
      );

      expect(plan.scheduleSlots[0].conflictWarning, contains('数据结构'));
      expect(plan.scheduleSlots[1].isValid, isFalse);
      expect(plan.scheduleSlots[1].selected, isFalse);
      expect(plan.taskEvents[0].isPossibleDuplicate, isTrue);
      expect(plan.taskEvents[0].selected, isFalse);
    });

    test('WF-1 syllabusInit converts week dates, runs quiz step B, commits atomically and rolls back cleanly', () async {
      final db = await _createInMemoryDb();
      final semesterStart = DateTime(2026, 9, 7); // 周一
      final gateway = _FakeAiGateway([
        jsonEncode({
          'workflowKind': 'syllabus_init',
          'summary': '已提取《编译原理》大纲、置顶速记与第 8 周实验 DDL',
          'subjects': [
            {'name': '编译原理', 'teacher': '王明教授', 'note': '闭卷 70% + 实验 30%'},
          ],
          'taskEvents': [
            {
              'subjectName': '编译原理',
              'kind': 'ddl',
              'title': '提交词法分析器实验',
              'relativeWeek': 8,
              'relativeWeekday': 5,
              'relativeTime': '23:59',
            },
          ],
          'courseNotes': [
            {
              'subjectName': '编译原理',
              'title': '编译原理课程大纲与考核',
              'markdown': '# 考核\n闭卷 70% + 实验 30%\n# 重点\n词法分析 DFA/NFA 转换与 LL(1) 文法。',
              'isPinned': true,
            },
          ],
          'quizTopics': [
            {'subjectName': '编译原理', 'chapter': '词法分析', 'focus': 'NFA转DFA', 'count': 2},
          ],
        }),
        jsonEncode({
          'questions': [
            {
              'chapter': '词法分析',
              'kind': 'single',
              'stem': '将 NFA 转换为等价 DFA 常用的经典算法是？',
              'options': {'A': '子集构造法', 'B': '拓扑排序', 'C': 'KMP', 'D': '回溯法'},
              'answer': 'A',
              'explanation': '子集构造法把 NFA 状态集合映射为 DFA 状态。',
            },
          ],
        }),
      ]);

      final orchestrator = AiOrchestratorService(gateway: gateway, db: db);
      final syllabusAtt = await DocumentExtractService.extractFromBytes(
        bytes: Uint8List.fromList(
          utf8.encode('# 编译原理教学大纲\n教师：王明教授\n第8周周五提交词法分析器实验。重点：NFA 转 DFA。'),
        ),
        fileName: '编译原理大纲.md',
      );

      final plan = await orchestrator.analyzeAndPlan(
        request: AiOrchestrationRequest(
          prompt: '解析大纲并出题',
          attachments: [syllabusAtt],
          generateQuizzes: true,
          quizCount: 4,
        ),
        context: AiContextSnapshot(
          semesterId: defaultSetId,
          semesterName: '2026 秋季学期',
          semesterStart: semesterStart,
          timeSlots: defaultTimeSlots,
          subjects: const [],
          courses: const [],
          pendingTasks: const [],
          now: DateTime(2026, 9, 10),
        ),
      );

      expect(plan.workflowKind, AiWorkflowKind.syllabusInit);
      expect(plan.subjects.length, 1);
      expect(plan.taskEvents.length, 1);
      // 第 8 周周五 = 2026-09-07 + (7 * 7 + 4) days = 2026-10-30 23:59
      expect(plan.taskEvents.first.event.dueAt, DateTime(2026, 10, 30, 23, 59));
      expect(plan.courseNotes.length, 1);
      expect(plan.quizQuestions.length, 1);
      expect(plan.quizQuestions.first.question.chapter, '词法分析');

      final commit = await db.applyAiActionPlan(plan);
      expect(commit.subjectCount, 1);
      expect(commit.taskCount, 1);
      expect(commit.noteCount, 1);
      expect(commit.quizCount, 1);

      final savedSubjects = await db.getSubjectsBySemester(defaultSetId);
      expect(savedSubjects.map((s) => s.name), contains('编译原理'));
      final savedQuizzes = await db.getQuizQuestionsBySubject(
        savedSubjects.first.id,
      );
      expect(savedQuizzes.length, 1);

      // 一键撤销
      await db.rollbackAiUndoSnapshot(commit.undoSnapshot);
      expect(await db.getSubjectsBySemester(defaultSetId), isEmpty);
      expect(await db.getTaskEvents(semesterId: defaultSetId), isEmpty);
    });

    test('WF-2 rescheduling splits original slot and undo restores full weeks', () async {
      final db = await _createInMemoryDb();
      final subj = Subject(
        id: 'sub-os',
        semesterId: defaultSetId,
        name: '操作系统原理',
        colorValue: presetColors[0],
      );
      await db.upsertSubject(subj);
      final origSlot = ScheduleSlot(
        id: 'slot-os-wed',
        subjectId: subj.id,
        day: 3,
        startPeriod: 1,
        duration: 2,
        room: '教一 102',
        activeWeeks: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10],
      );
      await db.upsertScheduleSlot(origSlot);

      final existingCourses = await db.getCoursesBySet(defaultSetId);
      final gateway = _FakeAiGateway([
        jsonEncode({
          'workflowKind': 'notice_schedule_ddl',
          'summary': '第 9 周操作系统调至教二 305',
          'scheduleSlots': [
            {
              'subjectName': '操统',
              'action': 'reschedule',
              'day': 3,
              'startPeriod': 1,
              'duration': 2,
              'room': '教二 305',
              'originalDay': 3,
              'originalStartPeriod': 1,
              'moveWeeks': [9],
            },
          ],
        }),
      ]);

      final orchestrator = AiOrchestratorService(gateway: gateway, db: db);
      final plan = await orchestrator.analyzeAndPlan(
        request: const AiOrchestrationRequest(
          prompt: '操统第9周周三1-2节调到教二305',
          generateQuizzes: false,
        ),
        context: AiContextSnapshot(
          semesterId: defaultSetId,
          semesterName: '测试学期',
          semesterStart: DateTime(2026, 9, 7),
          timeSlots: defaultTimeSlots,
          subjects: [subj],
          courses: existingCourses,
          pendingTasks: const [],
          now: DateTime(2026, 10, 1),
        ),
      );

      expect(plan.scheduleSlots.length, 1);
      expect(plan.scheduleSlots.first.splitOriginalSlotId, 'slot-os-wed');
      expect(plan.scheduleSlots.first.splitRemainingWeeks, [1, 2, 3, 4, 5, 6, 7, 8, 10]);

      final commit = await db.applyAiActionPlan(plan);
      final slotsAfter = await db.getScheduleSlotsBySubject(subj.id);
      expect(slotsAfter.length, 2);
      final origAfter = slotsAfter.firstWhere((s) => s.id == 'slot-os-wed');
      expect(origAfter.activeWeeks.contains(9), isFalse);

      await db.rollbackAiUndoSnapshot(commit.undoSnapshot);
      final slotsRolledBack = await db.getScheduleSlotsBySubject(subj.id);
      expect(slotsRolledBack.length, 1);
      expect(slotsRolledBack.first.activeWeeks, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
    });

    test('WF-5 wrongQuizReview queries SQLite wrong questions directly', () async {
      final db = await _createInMemoryDb();
      final subj = Subject(
        id: 'sub-dsa',
        semesterId: defaultSetId,
        name: '数据结构与算法',
        colorValue: presetColors[0],
      );
      await db.upsertSubject(subj);
      final q = QuizQuestion(
        id: 'q-wrong-1',
        subjectId: subj.id,
        chapter: '排序',
        kind: QuizQuestionKind.single,
        stem: 'Floyd 自底向上建堆的时间复杂度是？',
        options: const {'A': 'O(n)', 'B': 'O(n log n)'},
        answer: 'A',
      );
      await db.insertQuizQuestions([q]);
      await db.recordQuizAttempt(questionId: q.id, correct: false);

      final gateway = _FakeAiGateway([
        jsonEncode({
          'workflowKind': 'wrong_quiz_review',
          'summary': '已生成错题复习指南',
          'courseNotes': [
            {
              'subjectName': '数据结构与算法',
              'title': '排序易错点复盘',
              'markdown': '# 建堆复杂度\n精确复杂度为 O(n)。',
            },
          ],
          'taskEvents': [
            {
              'subjectName': '数据结构与算法',
              'kind': 'ddl',
              'title': '周六晚复习排序错题',
              'dueAt': '2026-11-28 20:00',
            },
          ],
        }),
      ]);

      final orchestrator = AiOrchestratorService(gateway: gateway, db: db);
      final plan = await orchestrator.analyzeAndPlan(
        request: const AiOrchestrationRequest(
          prompt: '把数构最近的错题整理成考前复习指南并安排周六复习',
          generateQuizzes: false,
        ),
        context: AiContextSnapshot(
          semesterId: defaultSetId,
          semesterName: '测试学期',
          semesterStart: DateTime(2026, 9, 7),
          timeSlots: defaultTimeSlots,
          subjects: [subj],
          courses: const [],
          pendingTasks: const [],
          now: DateTime(2026, 11, 25),
        ),
      );

      expect(
        gateway.capturedUserPrompts.first,
        contains('Floyd 自底向上建堆的时间复杂度是？'),
      );
      expect(plan.courseNotes.length, 1);
      expect(plan.taskEvents.length, 1);
    });

    test(
      'WF-5 multi-subject wrongQuizReview isolates Step B quiz generation per subject without mislabeling',
      () async {
        final db = await _createInMemoryDb();
        final subHistory = Subject(
          id: 'sub-history',
          semesterId: defaultSetId,
          name: '中国近现代史纲要',
          colorValue: presetColors[0],
        );
        final subDsa = Subject(
          id: 'sub-dsa',
          semesterId: defaultSetId,
          name: '数据结构与算法',
          colorValue: presetColors[1],
        );
        final subNet = Subject(
          id: 'sub-net',
          semesterId: defaultSetId,
          name: '计算机网络',
          colorValue: presetColors[2],
        );
        await db.upsertSubject(subHistory);
        await db.upsertSubject(subDsa);
        await db.upsertSubject(subNet);

        final qHist = QuizQuestion(
          id: 'q-wrong-hist',
          subjectId: subHistory.id,
          chapter: '辛亥革命',
          kind: QuizQuestionKind.single,
          stem: '中国历史上第一部具有资产阶级共和国宪法性质的法典是？',
          options: const {'A': '中华民国临时约法', 'B': '钦定宪法大纲'},
          answer: 'A',
        );
        final qDsa = QuizQuestion(
          id: 'q-wrong-dsa',
          subjectId: subDsa.id,
          chapter: '排序与查找',
          kind: QuizQuestionKind.single,
          stem: 'Floyd 自底向上建堆的时间复杂度是？',
          options: const {'A': 'O(n)', 'B': 'O(n log n)'},
          answer: 'A',
        );
        final qNet = QuizQuestion(
          id: 'q-wrong-net',
          subjectId: subNet.id,
          chapter: '传输层 TCP/UDP',
          kind: QuizQuestionKind.single,
          stem: 'TCP Reno 收到 3 个冗余 ACK 时如何调整 cwnd？',
          options: const {'A': '降至 1 MSS', 'B': '减半并快恢复'},
          answer: 'B',
        );
        await db.insertQuizQuestions([qHist, qDsa, qNet]);
        await db.recordQuizAttempt(questionId: qHist.id, correct: false);
        await db.recordQuizAttempt(questionId: qDsa.id, correct: false);
        await db.recordQuizAttempt(questionId: qNet.id, correct: false);

        final gateway = _FakeAiGateway([
          // Step A 规划：返回跨 3 门课的 quizTopics（中国近现代史纲要排在第一）
          jsonEncode({
            'workflowKind': 'wrong_quiz_review',
            'summary': '已整理三科高频错题并拆分为分科变式题计划',
            'quizTopics': [
              {
                'subjectName': '中国近现代史纲要',
                'chapter': '辛亥革命',
                'focus': '临时约法历史意义',
                'count': 2,
              },
              {
                'subjectName': '数据结构与算法',
                'chapter': '排序与查找',
                'focus': 'Floyd 建堆复杂度',
                'count': 2,
              },
              {
                'subjectName': '计算机网络',
                'chapter': '传输层 TCP/UDP',
                'focus': 'Reno 拥塞控制',
                'count': 2,
              },
            ],
          }),
          // Step B 第 1 科：中国近现代史纲要
          jsonEncode({
            'questions': [
              {
                'chapter': '辛亥革命',
                'kind': 'single',
                'stem': '《中华民国临时约法》确立的政治体制原则包括？',
                'options': {'A': '主权在民与三权分立', 'B': '君主立宪', 'C': '议行合一', 'D': '联省自治'},
                'answer': 'A',
                'explanation': '临时约法确立了资产阶级民主共和制与三权分立。',
              },
            ],
          }),
          // Step B 第 2 科：数据结构与算法
          jsonEncode({
            'questions': [
              {
                'chapter': '排序与查找',
                'kind': 'flashcard',
                'stem': '为什么 Floyd 自底向上建堆复杂度是 O(n)？',
                'options': {},
                'answer': '高层节点少、底层节点下沉高度小，按层求和收敛为线性 O(n)。',
                'explanation': '',
              },
            ],
          }),
          // Step B 第 3 科：计算机网络
          jsonEncode({
            'questions': [
              {
                'chapter': '传输层 TCP/UDP',
                'kind': 'single',
                'stem': 'TCP Reno 收到 3 个冗余 ACK 进入哪种状态？',
                'options': {'A': '快重传与快恢复', 'B': '慢启动重置为 1 MSS', 'C': '连接复位', 'D': '零窗口探测'},
                'answer': 'A',
                'explanation': '3 个冗余 ACK 触发快重传与快恢复。',
              },
            ],
          }),
        ]);

        final orchestrator = AiOrchestratorService(gateway: gateway, db: db);
        final plan = await orchestrator.analyzeAndPlan(
          request: const AiOrchestrationRequest(
            prompt: '整理最近错题本中的高频错因，出几道针对性变式题',
            workflowHint: AiWorkflowKind.wrongQuizReview,
            generateQuizzes: true,
            quizCount: 6,
          ),
          context: AiContextSnapshot(
            semesterId: defaultSetId,
            semesterName: '测试学期',
            semesterStart: DateTime(2026, 9, 7),
            timeSlots: defaultTimeSlots,
            subjects: [subHistory, subDsa, subNet],
            courses: const [],
            pendingTasks: const [],
            now: DateTime(2026, 11, 25),
          ),
        );

        // Step A (1 次) + Step B 分 3 科独立出题 (3 次) = 4 次调用
        expect(gateway.capturedUserPrompts.length, 4);
        // 严格隔离：中国近现代史纲要的出题材料绝不能混入 Floyd 或 TCP
        expect(gateway.capturedUserPrompts[1], contains('中国近现代史纲要'));
        expect(gateway.capturedUserPrompts[1], isNot(contains('Floyd')));
        expect(gateway.capturedUserPrompts[1], isNot(contains('TCP Reno')));
        // 数据结构出题材料不含辛亥革命或 TCP
        expect(gateway.capturedUserPrompts[2], contains('数据结构与算法'));
        expect(gateway.capturedUserPrompts[2], isNot(contains('临时约法')));
        expect(gateway.capturedUserPrompts[2], isNot(contains('TCP Reno')));
        // 计算机网络出题材料不含辛亥革命或 Floyd
        expect(gateway.capturedUserPrompts[3], contains('计算机网络'));
        expect(gateway.capturedUserPrompts[3], isNot(contains('临时约法')));
        expect(gateway.capturedUserPrompts[3], isNot(contains('Floyd')));

        // 归属校验：每道题精确落回各自真实课程，不再全部贴成「中国近现代史纲要」
        expect(plan.quizQuestions.length, 3);
        final byStem = {
          for (final op in plan.quizQuestions) op.question.stem: op,
        };
        final histOp = byStem.entries
            .firstWhere((e) => e.key.contains('临时约法'))
            .value;
        final dsaOp = byStem.entries
            .firstWhere((e) => e.key.contains('Floyd'))
            .value;
        final netOp = byStem.entries
            .firstWhere((e) => e.key.contains('TCP Reno'))
            .value;

        expect(histOp.subjectName, '中国近现代史纲要');
        expect(histOp.question.subjectId, subHistory.id);
        expect(dsaOp.subjectName, '数据结构与算法');
        expect(dsaOp.question.subjectId, subDsa.id);
        expect(netOp.subjectName, '计算机网络');
        expect(netOp.question.subjectId, subNet.id);
      },
    );
  });

  group('Task reminders & SecureCredentialStorage', () {
    test('buildTaskReminderPlans filters done/past tasks and sorts chronologically', () {
      final now = DateTime(2026, 11, 20, 10, 0);
      final plans = buildTaskReminderPlans(
        now: now,
        tasks: [
          TaskEvent(
            id: 't-late',
            semesterId: defaultSetId,
            title: '期末考',
            kind: TaskEventKind.exam,
            dueAt: DateTime(2026, 11, 25, 14, 0),
            reminderMinutesBefore: 120,
          ),
          TaskEvent(
            id: 't-early',
            semesterId: defaultSetId,
            title: '实验报告',
            dueAt: DateTime(2026, 11, 21, 18, 0),
            reminderMinutesBefore: 60,
          ),
          TaskEvent(
            id: 't-done',
            semesterId: defaultSetId,
            title: '已完成作业',
            dueAt: DateTime(2026, 11, 22, 18, 0),
            isDone: true,
          ),
          TaskEvent(
            id: 't-past',
            semesterId: defaultSetId,
            title: '已过期作业',
            dueAt: DateTime(2026, 11, 20, 10, 30),
            reminderMinutesBefore: 60,
          ),
        ],
      );
      expect(plans.length, 2);
      expect(plans.first.task.id, 't-early');
      expect(plans.last.task.id, 't-late');
    });

    test('SecureCredentialStorage migrates legacy plaintext and decrypts', () async {
      SharedPreferences.setMockInitialValues({'ocrApiKey': 'plain-secret-key'});
      final prefs = await SharedPreferences.getInstance();
      final storage = SecureCredentialStorage(
        protect: (p) async => base64Encode(utf8.encode('enc:$p')),
        unprotect: (c) async =>
            utf8.decode(base64Decode(c)).replaceFirst('enc:', ''),
      );

      final firstRead = await storage.read(prefs, 'ocrApiKey');
      expect(firstRead, 'plain-secret-key');
      expect(prefs.getString('ocrApiKey'), startsWith('enc:v1:'));

      final secondRead = await storage.read(prefs, 'ocrApiKey');
      expect(secondRead, 'plain-secret-key');
    });
  });

  group('Global AI Workbench Widget Tests (Desktop & Mobile)', () {
    Future<({Database raw, DatabaseService db, Widget widget})> buildTestApp(
      WidgetTester tester, {
      required Size size,
      AiGateway? gatewayOverride,
      Future<void> Function(DatabaseService db)? seed,
    }) async {
      final setup = await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        final raw = await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            version: WorkspaceDatabaseSchema.version,
            singleInstance: false,
            onConfigure: (d) async => d.execute('PRAGMA foreign_keys = ON'),
            onCreate: (d, _) async {
              await WorkspaceDatabaseSchema.createV5Tables(d);
              await WorkspaceDatabaseSchema.seedDefaultWorkspace(d);
            },
          ),
        );
        final db = DatabaseService.withDatabase(raw);
        if (seed != null) await seed(db);
        final settings = SettingsProvider();
        await settings.init();
        final schedule = _StubScheduleProvider();
        final workspace = WorkspaceProvider(db: db);
        await workspace.syncSemester(schedule.activeSetId);
        final cloud = CloudSyncProvider(db: db);
        await cloud.init(supabaseUrl: '', supabaseAnonKey: '');
        return (
          raw: raw,
          db: db,
          settings: settings,
          schedule: schedule,
          workspace: workspace,
          cloud: cloud,
        );
      });
      final s = setup!;

      final widget = MultiProvider(
        providers: [
          ChangeNotifierProvider<ScheduleProvider>.value(value: s.schedule),
          ChangeNotifierProvider<WorkspaceProvider>.value(value: s.workspace),
          ChangeNotifierProvider<SettingsProvider>.value(value: s.settings),
          ChangeNotifierProvider<CloudSyncProvider>.value(value: s.cloud),
        ],
        child: MaterialApp(
          theme: buildLightTheme(s.settings.seedColor),
          home: MediaQuery(
            data: MediaQueryData(size: size),
            child: gatewayOverride == null
                ? const HomePage()
                : Builder(
                    builder: (context) => Scaffold(
                      body: Center(
                        child: FilledButton(
                          onPressed: () => AiAssistantSheet.show(
                            context,
                            gatewayOverride: gatewayOverride,
                            dbOverride: s.db,
                          ),
                          child: const Text('OPEN_AI'),
                        ),
                      ),
                    ),
                  ),
          ),
        ),
      );
      return (raw: s.raw, db: s.db, widget: widget);
    }

    testWidgets('Desktop sidebar shows AI trigger & Ctrl+K offers AI query fallback', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final app = await buildTestApp(tester, size: const Size(1280, 800));
      addTearDown(() async => tester.runAsync(app.raw.close));

      await tester.pumpWidget(app.widget);
      await tester.pumpAndSettle();

      expect(find.text('AI 助手'), findsAtLeastNWidgets(1));

      // 打开 Ctrl+K 命令面板并验证自然语言兜底项
      await tester.tap(find.text('搜索或跳转…'));
      await tester.pumpAndSettle();
      expect(find.text('AI 助手（对话 / 文档 / 调课 / 出题）'), findsOneWidget);

      await tester.enterText(find.byType(TextField).first, '把明天高数课改到教三201');
      await tester.pumpAndSettle();
      expect(find.text('向 AI 助手提问或编排「把明天高数课改到教三201」'), findsOneWidget);
    });

    testWidgets('Desktop AiAssistantSheet enforces disambiguation before commit', (
      tester,
    ) async {
      final fakeGateway = _FakeAiGateway([
        jsonEncode({
          'workflowKind': 'notice_schedule_ddl',
          'summary': '识别出 1 条高数作业 DDL',
          'taskEvents': [
            {
              'subjectName': '高数',
              'kind': 'ddl',
              'title': '完成微积分作业三',
              'dueAt': '2026-11-28 23:59',
            },
          ],
        }),
      ]);

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final app = await buildTestApp(
        tester,
        size: const Size(1280, 800),
        gatewayOverride: fakeGateway,
        seed: (db) async {
          await db.upsertSubject(
            Subject(
              id: 's-math-1',
              semesterId: defaultSetId,
              name: '高等数学(一)',
              colorValue: presetColors[0],
            ),
          );
          await db.upsertSubject(
            Subject(
              id: 's-math-2',
              semesterId: defaultSetId,
              name: '高等数学(二)',
              colorValue: presetColors[1],
            ),
          );
        },
      );
      addTearDown(() async => tester.runAsync(app.raw.close));

      await tester.pumpWidget(app.widget);
      await tester.pumpAndSettle();

      await tester.tap(find.text('OPEN_AI'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '高数作业三 11月28日截止');
      await tester.tap(find.text('开始分析预览'));
      await tester.pumpAndSettle();

      // 存在高数(一)/(二)歧义 -> 写入按钮锁定为提示文案
      expect(find.text('请先确认归属科目'), findsOneWidget);

      // 点击选择「高等数学(二)」完成消歧
      await tester.tap(find.textContaining('已有：高等数学(二)'));
      await tester.pumpAndSettle();

      expect(find.text('确认写入 (1 项)'), findsOneWidget);
      await tester.tap(find.text('确认写入 (1 项)'));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (find.text('全局 AI 工作台').evaluate().isEmpty) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
      }
      await tester.pump(const Duration(milliseconds: 250));

      final savedTasks = await tester.runAsync(
        () => app.db.getTaskEvents(semesterId: defaultSetId),
      );
      expect(savedTasks, isNotNull);
      expect(savedTasks!.length, 1);
      expect(savedTasks.first.title, '完成微积分作业三');
      expect(savedTasks.first.subjectId, 's-math-2');
      expect(find.text('撤销'), findsOneWidget);

      // 消耗 AppToast 6 秒自动关闭计时器，避免 testWidgets 遗留未完成 Timer
      await tester.pump(const Duration(seconds: 7));
      await tester.pump(const Duration(milliseconds: 300));
    });

    testWidgets('Android phone width (<840px) exposes AI tab and quick overlay cleanly', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final app = await buildTestApp(tester, size: const Size(390, 844));
      addTearDown(() async => tester.runAsync(app.raw.close));

      await tester.pumpWidget(app.widget);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('quick_ai_fab')), findsOneWidget);
      final aiNavItem = find.descendant(
        of: find.byType(NavigationBar),
        matching: find.text('AI'),
      );
      expect(aiNavItem, findsOneWidget);
      await tester.tap(aiNavItem);
      await tester.pumpAndSettle();
      expect(find.text('你好，有什么我能帮你的吗？'), findsOneWidget);
    });
  });
}

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/ai/ai_chat_models.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/providers/ai_chat_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/services/ai_orchestrator_service.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/document_extract_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _StubRichAiGateway implements RichAiGateway {
  _StubRichAiGateway({
    required this.onCompleteRich,
  });

  final Future<AiCompletionResult> Function({
    required String systemPrompt,
    required String userPrompt,
    required List<AiChatTurn> history,
    required List<AiImagePayload> images,
    required AiResponseFormat responseFormat,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  })
  onCompleteRich;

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
    final res = await completeRich(
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      cancelToken: cancelToken,
      onDelta: onDelta,
    );
    return res.content;
  }

  @override
  Future<AiCompletionResult> completeRich({
    required String systemPrompt,
    required String userPrompt,
    List<AiChatTurn> history = const [],
    List<AiImagePayload> images = const [],
    AiResponseFormat responseFormat = AiResponseFormat.text,
    int? maxTokens,
    double temperature = 0.2,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  }) {
    return onCompleteRich(
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      history: history,
      images: images,
      responseFormat: responseFormat,
      cancelToken: cancelToken,
      onDelta: onDelta,
      onReasoningDelta: onReasoningDelta,
    );
  }
}

class _LegacyOnlyAiGateway implements AiGateway {
  _LegacyOnlyAiGateway(this.reply);

  final String reply;
  int calls = 0;
  String? lastSystemPrompt;
  String? lastUserPrompt;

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
    calls++;
    lastSystemPrompt = systemPrompt;
    lastUserPrompt = userPrompt;
    onDelta?.call(reply);
    return reply;
  }
}

Future<Database> _openV5OnlyRawDb() async {
  return databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: 5,
      singleInstance: false,
      onConfigure: DatabaseService.onConfigure,
      onCreate: (db, _) async {
        await WorkspaceDatabaseSchema.createV5Tables(db);
        await WorkspaceDatabaseSchema.seedDefaultWorkspace(db);
      },
    ),
  );
}

Future<({Database raw, DatabaseService db})> _openV6InMemoryDb() async {
  final raw = await databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: WorkspaceDatabaseSchema.version,
      singleInstance: false,
      onConfigure: DatabaseService.onConfigure,
      onCreate: DatabaseService.onCreate,
      onUpgrade: DatabaseService.onUpgrade,
      onOpen: (db) async {
        await WorkspaceDatabaseSchema.ensureUniqueConstraints(db);
        await WorkspaceDatabaseSchema.ensureAiChatTables(db);
      },
    ),
  );
  return (raw: raw, db: DatabaseService.withDatabase(raw));
}

AiContextSnapshot _sampleContext({
  List<Subject> subjects = const [],
  List<Course> courses = const [],
  List<TaskEvent> pendingTasks = const [],
}) {
  return AiContextSnapshot(
    semesterId: defaultSetId,
    semesterName: '2026秋季学期',
    semesterStart: DateTime(2026, 9, 7),
    timeSlots: defaultTimeSlots,
    subjects: subjects,
    courses: courses,
    pendingTasks: pendingTasks,
    now: DateTime(2026, 9, 14, 10, 0), // Monday week 2
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('SQLite v5 -> v6 migration & lazy table creation', () {
    test('Schema v6 keeps syncableTables strictly unchanged', () {
      expect(WorkspaceDatabaseSchema.version, 6);
      expect(
        WorkspaceDatabaseSchema.syncableTables,
        isNot(contains('ai_chat_conversations')),
      );
      expect(
        WorkspaceDatabaseSchema.syncableTables,
        isNot(contains('ai_chat_messages')),
      );
      expect(WorkspaceDatabaseSchema.syncableTables.length, 8);
    });

    test('v5 -> v6 onUpgrade preserves all existing v5 rows and adds AI tables', () async {
      final raw = await _openV5OnlyRawDb();
      addTearDown(raw.close);

      final v5Service = DatabaseService.withDatabase(raw);
      final subj = Subject(
        id: 'sub-v5-1',
        semesterId: defaultSetId,
        name: '高等数学',
        teacher: '李教授',
        colorValue: presetColors[0],
      );
      await v5Service.upsertSubject(subj);
      await v5Service.upsertScheduleSlot(
        ScheduleSlot(
          id: 'slot-v5-1',
          subjectId: subj.id,
          day: 1,
          startPeriod: 1,
          duration: 2,
          room: 'A101',
          activeWeeks: const [1, 2, 3],
        ),
      );
      await v5Service.upsertTaskEvent(
        TaskEvent(
          id: 'task-v5-1',
          semesterId: defaultSetId,
          subjectId: subj.id,
          title: '高数第一次作业',
          dueAt: DateTime(2026, 10, 1, 23, 59),
        ),
      );

      // Simulate SQLite upgrade from v5 -> v6
      await DatabaseService.onUpgrade(raw, 5, 6);

      // Verify v5 data is intact
      final subjects = await v5Service.getSubjectsBySemester(defaultSetId);
      expect(subjects.map((s) => s.id), ['sub-v5-1']);
      final slots = await v5Service.getScheduleSlotsBySubject('sub-v5-1');
      expect(slots.map((s) => s.id), ['slot-v5-1']);
      final tasks = await v5Service.getTaskEvents(semesterId: defaultSetId);
      expect(tasks.map((t) => t.id), ['task-v5-1']);

      // Verify v6 tables exist
      final tables = await raw.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name IN ('ai_chat_conversations', 'ai_chat_messages')",
      );
      expect(tables.length, 2);
    });

    test('lazy ensureAiChatTables allows CRUD on injected v5-only test DB', () async {
      final raw = await _openV5OnlyRawDb();
      addTearDown(raw.close);

      // Intentionally skip onUpgrade; inject raw v5 DB directly
      final db = DatabaseService.withDatabase(raw);

      expect(await db.listAiConversations(), isEmpty);
      expect(await db.aiConversationExists('missing'), isFalse);

      final conv = AiChatConversation(id: 'conv-lazy', title: '惰性建表验证');
      await db.upsertAiConversation(conv);
      expect(await db.aiConversationExists('conv-lazy'), isTrue);

      final msg = AiChatMessage(
        id: 'msg-lazy',
        conversationId: 'conv-lazy',
        role: 'user',
        content: '你好',
      );
      await db.upsertAiMessage(msg);
      final msgs = await db.listAiMessages('conv-lazy');
      expect(msgs.length, 1);
      expect(msgs.first.content, '你好');
    });
  });

  group('AiActionPlan full JSON round-trip', () {
    test('round-trips root, resolution, reschedule slot, task, note & quiz fields', () {
      final original = AiActionPlan(
        workflowKind: AiWorkflowKind.noticeScheduleDdl,
        summary: '第9周调课与期中考试同步提取',
        activeSemesterId: defaultSetId,
        activeSemesterName: '2026秋季学期',
        targetSemesterMode: AiTargetSemesterMode.createNewSemester,
        newSemesterName: '2027春季学期',
        newSemesterStart: DateTime(2027, 3, 1),
        subjectResolutions: [
          AiSubjectResolution(
            key: '操作系统',
            proposedName: '操作系统原理',
            proposedTeacher: '张老师',
            proposedColorValue: presetColors[2],
            proposedNote: '闭卷考试',
            assignedSubjectId: 'sub-os',
            matchedSubjectId: 'sub-os',
            matchedSubjectName: '操作系统原理',
            confidence: 0.89,
            candidates: const [
              AiSubjectCandidate(
                subjectId: 'sub-os',
                name: '操作系统原理',
                teacher: '张老师',
                colorValue: 0xFF2196F3,
                score: 0.89,
              ),
            ],
            isAmbiguous: true,
            createNew: false,
            userConfirmed: true,
          ),
        ],
        subjects: [
          StagedSubjectOp(
            id: 'op-sub-1',
            resolutionKey: '操作系统',
            subjectId: 'sub-os',
            semesterId: defaultSetId,
            name: '操作系统原理',
            teacher: '张老师',
            colorValue: presetColors[2],
            note: '闭卷考试',
            isNew: false,
            selected: true,
            validationWarning: null,
            sourceFile: 'notice.pdf',
          ),
        ],
        scheduleSlots: [
          StagedScheduleSlotOp(
            id: 'op-slot-1',
            slotId: 'slot-new-1',
            resolutionKey: '操作系统',
            subjectId: 'sub-os',
            subjectName: '操作系统原理',
            day: 4,
            startPeriod: 3,
            duration: 2,
            room: '教二 305',
            activeWeeks: const [9],
            isReschedule: true,
            beforeSummary: '原：周三 1-2节 教一101',
            splitOriginalSlotId: 'slot-orig-1',
            splitRemainingWeeks: const [1, 2, 3, 4, 5, 6, 7, 8, 10],
            conflictWarning: '与「计算机网络」第9周冲突',
            selected: false,
            validationWarning: '存在时间冲突请确认',
            sourceFile: 'notice.pdf',
          ),
        ],
        taskEvents: [
          StagedTaskEventOp(
            id: 'op-task-1',
            event: TaskEvent(
              id: 'task-1',
              semesterId: defaultSetId,
              subjectId: 'sub-os',
              kind: TaskEventKind.exam,
              title: '期中测验',
              dueAt: DateTime(2026, 11, 5, 14, 30),
              location: 'A201',
              note: '开卷',
              isDone: false,
              reminderMinutesBefore: 120,
            ),
            resolutionKey: '操作系统',
            subjectName: '操作系统原理',
            isPossibleDuplicate: true,
            duplicateReason: '已存在相近时间的同类任务',
            selected: false,
            validationWarning: '疑似重复任务',
            sourceFile: 'notice.pdf',
          ),
        ],
        courseNotes: [
          StagedCourseNoteOp(
            id: 'op-note-1',
            note: CourseNote(
              id: 'note-1',
              subjectId: 'sub-os',
              title: '调课备注',
              markdown: '# 第九周调课\n改至周四 3-4 节',
              isPinned: true,
            ),
            resolutionKey: '操作系统',
            subjectName: '操作系统原理',
            selected: true,
            sourceFile: 'notice.pdf',
          ),
        ],
        quizQuestions: [
          StagedQuizQuestionOp(
            id: 'op-quiz-1',
            question: QuizQuestion(
              id: 'quiz-1',
              subjectId: 'sub-os',
              chapter: '进程调度',
              kind: QuizQuestionKind.single,
              stem: '时间片轮转适合什么场景？',
              options: const {'A': '分时系统', 'B': '批处理'},
              answer: 'A',
              explanation: '保证交互响应时间。',
            ),
            resolutionKey: '操作系统',
            subjectName: '操作系统原理',
            selected: true,
            sourceFile: 'notes.md',
          ),
        ],
        warnings: const ['部分周次需人工确认'],
        truncationNotes: const ['附件第50页后已截断'],
      );

      final encoded = jsonEncode(original.toJson());
      final restored = AiActionPlan.fromJson(
        Map<String, dynamic>.from(jsonDecode(encoded) as Map),
      );

      expect(restored.workflowKind, AiWorkflowKind.noticeScheduleDdl);
      expect(restored.summary, original.summary);
      expect(restored.targetSemesterMode, AiTargetSemesterMode.createNewSemester);
      expect(restored.newSemesterName, '2027春季学期');
      expect(restored.newSemesterStart, DateTime(2027, 3, 1));
      expect(restored.warnings, ['部分周次需人工确认']);
      expect(restored.truncationNotes, ['附件第50页后已截断']);

      expect(restored.subjectResolutions.length, 1);
      final res = restored.subjectResolutions.first;
      expect(res.candidates.length, 1);
      expect(res.candidates.first.score, 0.89);
      expect(res.isAmbiguous, isTrue);
      expect(res.createNew, isFalse);
      expect(res.userConfirmed, isTrue);

      expect(restored.scheduleSlots.length, 1);
      final slot = restored.scheduleSlots.first;
      expect(slot.slotId, 'slot-new-1');
      expect(slot.isReschedule, isTrue);
      expect(slot.beforeSummary, '原：周三 1-2节 教一101');
      expect(slot.splitOriginalSlotId, 'slot-orig-1');
      expect(slot.splitRemainingWeeks, [1, 2, 3, 4, 5, 6, 7, 8, 10]);
      expect(slot.conflictWarning, '与「计算机网络」第9周冲突');
      expect(slot.selected, isFalse);
      expect(slot.validationWarning, '存在时间冲突请确认');
      expect(slot.sourceFile, 'notice.pdf');

      expect(restored.taskEvents.length, 1);
      final task = restored.taskEvents.first;
      expect(task.event.kind, TaskEventKind.exam);
      expect(task.event.dueAt, DateTime(2026, 11, 5, 14, 30));
      expect(task.isPossibleDuplicate, isTrue);
      expect(task.duplicateReason, '已存在相近时间的同类任务');
      expect(task.selected, isFalse);

      expect(restored.courseNotes.first.note.isPinned, isTrue);
      expect(restored.quizQuestions.first.question.options['A'], '分时系统');

      // Ensure deserialized plan remains mutable for target disambiguation
      restored.resolveSubjectTarget('操作系统', newUuidIfCreate: 'sub-new-uuid');
      expect(restored.scheduleSlots.first.subjectId, 'sub-new-uuid');
      expect(restored.taskEvents.first.event.subjectId, 'sub-new-uuid');
    });
  });

  group('Conversation CRUD, Search, Cascade Delete & Time Grouping', () {
    test('supports search (title + message content + LIKE escaping), pin, rename & cascade delete', () async {
      final ctx = await _openV6InMemoryDb();
      addTearDown(ctx.raw.close);
      final db = ctx.db;

      final c1 = AiChatConversation(
        id: 'c1',
        title: '编译原理问答',
        createdAt: DateTime(2026, 12, 5, 10, 0),
        updatedAt: DateTime(2026, 12, 5, 10, 0),
      );
      final c2 = AiChatConversation(
        id: 'c2',
        title: '100%_覆盖率测试',
        createdAt: DateTime(2026, 12, 4, 10, 0),
        updatedAt: DateTime(2026, 12, 4, 10, 0),
      );
      await db.upsertAiConversation(c1);
      await db.upsertAiConversation(c2);

      await db.upsertAiMessage(
        AiChatMessage(
          id: 'm1',
          conversationId: 'c1',
          role: 'user',
          content: '请解释一下 LL(1) 文法中的 FIRST 集计算',
          createdAt: DateTime(2026, 12, 5, 10, 1),
        ),
      );
      await db.upsertAiMessage(
        AiChatMessage(
          id: 'm2',
          conversationId: 'c1',
          role: 'assistant',
          content: 'FIRST 集定义为可推导出的终结符首字母集合。',
          createdAt: DateTime(2026, 12, 5, 10, 2),
        ),
      );

      // Verify metadata update (no cascade delete when updating conversation!)
      final list = await db.listAiConversations();
      expect(list.first.id, 'c1');
      expect(list.first.messageCount, 2);
      expect(list.first.lastMessagePreview, contains('FIRST 集'));

      // Search matches inner message content
      final foundFirst = await db.searchAiConversations('LL(1)');
      expect(foundFirst.map((c) => c.id), ['c1']);

      // Search escapes '%' literally
      final foundLiteralPercent = await db.searchAiConversations('100%_');
      expect(foundLiteralPercent.map((c) => c.id), ['c2']);

      // Rename & pin keep messages intact (in-place update, never REPLACE)
      await db.renameAiConversation('c1', '编译原理复习');
      await db.setAiConversationPinned('c2', true);
      final afterPin = await db.listAiConversations();
      expect(afterPin.first.id, 'c2');
      expect(afterPin.first.isPinned, isTrue);
      expect(afterPin[1].title, '编译原理复习');
      expect((await db.listAiMessages('c1')).length, 2);

      // Delete single message updates count & preview
      await db.deleteAiMessage('m2');
      final c1AfterMsgDel = (await db.listAiConversations()).firstWhere(
        (c) => c.id == 'c1',
      );
      expect(c1AfterMsgDel.messageCount, 1);
      expect(c1AfterMsgDel.lastMessagePreview, contains('LL(1)'));

      // Delete conversation cascades to ai_chat_messages
      await db.deleteAiConversation('c1');
      expect(await db.aiConversationExists('c1'), isFalse);
      final orphanMsgs = await ctx.raw.query(
        'ai_chat_messages',
        where: 'conversation_id = ?',
        whereArgs: ['c1'],
      );
      expect(orphanMsgs, isEmpty);
    });

    test('groupConversationsByTime buckets pinned, today, last7Days, last30Days and older', () {
      final now = DateTime(2026, 12, 5, 15, 30);
      final convs = [
        AiChatConversation(
          id: 'old',
          title: '更早',
          updatedAt: DateTime(2026, 10, 1, 12, 0),
        ),
        AiChatConversation(
          id: 'm30',
          title: '近30天',
          updatedAt: DateTime(2026, 11, 20, 12, 0),
        ),
        AiChatConversation(
          id: 'w7',
          title: '近7天',
          updatedAt: DateTime(2026, 12, 2, 9, 0),
        ),
        AiChatConversation(
          id: 'td',
          title: '今天',
          updatedAt: DateTime(2026, 12, 5, 8, 0),
        ),
        AiChatConversation(
          id: 'pin',
          title: '置顶旧对话',
          isPinned: true,
          updatedAt: DateTime(2026, 9, 1, 8, 0),
        ),
      ];

      final grouped = groupConversationsByTime(convs, now: now);
      expect(grouped.keys.toList(), [
        AiChatTimeGroup.pinned,
        AiChatTimeGroup.today,
        AiChatTimeGroup.last7Days,
        AiChatTimeGroup.last30Days,
        AiChatTimeGroup.older,
      ]);
      expect(grouped[AiChatTimeGroup.pinned]!.single.id, 'pin');
      expect(grouped[AiChatTimeGroup.today]!.single.id, 'td');
      expect(grouped[AiChatTimeGroup.last7Days]!.single.id, 'w7');
      expect(grouped[AiChatTimeGroup.last30Days]!.single.id, 'm30');
      expect(grouped[AiChatTimeGroup.older]!.single.id, 'old');
    });
  });

  group('AiChatProvider behavior, caching, consent & concurrency', () {
    test('lazyInit keeps provider inert during init() without touching DB', () async {
      var openerCalls = 0;
      final db = DatabaseService.withOpener(() async {
        openerCalls++;
        throw StateError('Should not open DB when lazyInit is true');
      });
      final provider = AiChatProvider(db: db, lazyInit: true);
      await provider.init();
      expect(openerCalls, 0);
      expect(provider.initialized, isFalse);
      expect(provider.conversations, isEmpty);
    });

    test('enforces P1-20 consent check before invoking gateway', () async {
      final ctx = await _openV6InMemoryDb();
      addTearDown(ctx.raw.close);
      SharedPreferences.setMockInitialValues({});
      final settings = SettingsProvider();
      await settings.init();

      var gatewayInvoked = false;
      final gateway = _StubRichAiGateway(
        onCompleteRich: ({
          required systemPrompt,
          required userPrompt,
          required history,
          required images,
          required responseFormat,
          cancelToken,
          onDelta,
          onReasoningDelta,
        }) async {
          gatewayInvoked = true;
          return const AiCompletionResult(content: 'ok');
        },
      );

      final provider = AiChatProvider(db: ctx.db, gatewayOverride: gateway);
      await provider.init();

      final blocked = await provider.sendMessage(
        promptOverride: '你好',
        settings: settings,
        consentGranted: false,
      );
      expect(blocked, isNull);
      expect(gatewayInvoked, isFalse);
      expect(provider.errorMessage, contains('P1-20'));

      // Grant consent -> proceeds
      await settings.setAiDataConsent(settings.aiRouteMode, true);
      final allowed = await provider.sendMessage(
        promptOverride: '你好',
        settings: settings,
      );
      expect(allowed, isNotNull);
      expect(gatewayInvoked, isTrue);
    });

    test('chat mode sends up to 12 non-errored turns, respects context toggle & supports legacy gateway', () async {
      final ctx = await _openV6InMemoryDb();
      addTearDown(ctx.raw.close);

      List<AiChatTurn> capturedHistory = [];
      String capturedSystemPrompt = '';

      final richGateway = _StubRichAiGateway(
        onCompleteRich: ({
          required systemPrompt,
          required userPrompt,
          required history,
          required images,
          required responseFormat,
          cancelToken,
          onDelta,
          onReasoningDelta,
        }) async {
          capturedSystemPrompt = systemPrompt;
          capturedHistory = history;
          onReasoningDelta?.call('思考中');
          onDelta?.call('回答正文');
          return const AiCompletionResult(
            content: '回答正文',
            reasoningContent: '思考中',
          );
        },
      );

      final conv = AiChatConversation(id: 'conv-hist', title: '长对话');
      await ctx.db.upsertAiConversation(conv);
      // Insert 15 valid messages + 1 errored message
      for (var i = 0; i < 15; i++) {
        await ctx.db.upsertAiMessage(
          AiChatMessage(
            id: 'msg-$i',
            conversationId: 'conv-hist',
            role: i.isEven ? 'user' : 'assistant',
            content: '消息 $i',
            createdAt: DateTime(2026, 12, 5, 10, i),
          ),
        );
      }
      await ctx.db.upsertAiMessage(
        AiChatMessage(
          id: 'msg-err',
          conversationId: 'conv-hist',
          role: 'assistant',
          content: '',
          errorMessage: '网络超时',
          createdAt: DateTime(2026, 12, 5, 10, 20),
        ),
      );

      final provider = AiChatProvider(db: ctx.db, gatewayOverride: richGateway);
      await provider.init();
      await provider.selectConversation('conv-hist');

      final snap = _sampleContext(
        courses: [
          Course(
            id: 'c1',
            name: '量子力学',
            day: 1,
            startPeriod: 1,
            duration: 2,
            room: '理学院201',
            activeWeeks: const [1, 2, 3],
            colorValue: presetColors[0],
          ),
        ],
        pendingTasks: [
          TaskEvent(
            id: 't1',
            semesterId: defaultSetId,
            title: 'SECRET_DDL_999',
            dueAt: DateTime(2026, 9, 20, 23, 59),
          ),
        ],
      );

      final reply = await provider.sendMessage(
        promptOverride: '今天有什么课？',
        contextSnapshot: snap,
        includeWorkspaceContext: true,
        consentGranted: true,
      );
      expect(reply?.content, '回答正文');
      expect(reply?.reasoningContent, '思考中');
      expect(capturedHistory.length, 12);
      expect(capturedHistory.any((t) => t.content.isEmpty), isFalse);
      expect(capturedHistory.first.content, '消息 3');
      expect(capturedSystemPrompt, contains('量子力学'));
      expect(capturedSystemPrompt, contains('SECRET_DDL_999'));

      // Disable workspace context & verify redaction
      await provider.sendMessage(
        promptOverride: '总结概念',
        contextSnapshot: snap,
        includeWorkspaceContext: false,
        consentGranted: true,
      );
      expect(capturedSystemPrompt, isNot(contains('量子力学')));
      expect(capturedSystemPrompt, isNot(contains('SECRET_DDL_999')));

      // Legacy AiGateway fallback works
      final legacyGw = _LegacyOnlyAiGateway('旧网关回复');
      final legacyProvider = AiChatProvider(
        db: ctx.db,
        gatewayOverride: legacyGw,
      );
      await legacyProvider.init();
      final legacyReply = await legacyProvider.sendMessage(
        promptOverride: '测试旧网关',
        consentGranted: true,
      );
      expect(legacyReply?.content, '旧网关回复');
      expect(legacyGw.calls, 1);
    });

    test('plan mode persists AiActionPlan JSON & handles commit/undo status transitions', () async {
      final ctx = await _openV6InMemoryDb();
      addTearDown(ctx.raw.close);

      final gw = _LegacyOnlyAiGateway(
        jsonEncode({
          'workflowKind': 'notice_schedule_ddl',
          'summary': '提取 1 条作业 DDL',
          'taskEvents': [
            {
              'subjectName': '高等数学',
              'kind': 'ddl',
              'title': '高数第三章习题',
              'dueAt': '2026-09-25 23:59',
            },
          ],
        }),
      );

      final provider = AiChatProvider(db: ctx.db, gatewayOverride: gw);
      await provider.init();
      provider.setPlanMode(true);

      final assistantMsg = await provider.sendMessage(
        promptOverride: '周五前交高数第三章习题',
        contextSnapshot: _sampleContext(),
        consentGranted: true,
      );

      expect(assistantMsg, isNotNull);
      expect(assistantMsg!.mode, AiChatMessageMode.plan);
      expect(assistantMsg.commitStatus, AiChatCommitStatus.pending);
      expect(assistantMsg.plan, isNotNull);
      expect(assistantMsg.plan!.taskEvents.length, 1);

      await provider.markPlanCommitted(assistantMsg.id);
      expect(
        provider.activeMessages.last.commitStatus,
        AiChatCommitStatus.committed,
      );

      await provider.markPlanUndone(assistantMsg.id);
      expect(
        provider.activeMessages.last.commitStatus,
        AiChatCommitStatus.undone,
      );

      // Re-read from DB to confirm persistence
      final fromDb = await ctx.db.listAiMessages(provider.activeConversationId!);
      expect(fromDb.last.commitStatus, AiChatCommitStatus.undone);
      expect(fromDb.last.plan?.taskEvents.first.event.title, '高数第三章习题');
    });

    test('attachment cache supports retry/forceChatMode in session and fails gracefully post-restart', () async {
      final ctx = await _openV6InMemoryDb();
      addTearDown(ctx.raw.close);

      final att = await DocumentExtractService.extractFromBytes(
        bytes: Uint8List.fromList(utf8.encode('# 离散数学\n第5周交图论作业')),
        fileName: 'discrete.md',
      );

      var callCount = 0;
      final gw = _StubRichAiGateway(
        onCompleteRich: ({
          required systemPrompt,
          required userPrompt,
          required history,
          required images,
          required responseFormat,
          cancelToken,
          onDelta,
          onReasoningDelta,
        }) async {
          callCount++;
          if (callCount == 1) {
            return AiCompletionResult(
              content: jsonEncode({
                'workflowKind': 'notice_schedule_ddl',
                'summary': '识别 1 条离散数学作业',
                'taskEvents': [
                  {
                    'subjectName': '离散数学',
                    'kind': 'ddl',
                    'title': '图论作业',
                    'dueAt': '2026-10-10 23:59',
                  },
                ],
              }),
            );
          }
          expect(userPrompt, contains('第5周交图论作业'));
          return const AiCompletionResult(content: '纯对话总结：第5周交图论作业');
        },
      );

      final provider = AiChatProvider(db: ctx.db, gatewayOverride: gw);
      await provider.init();
      provider.setPlanMode(true);
      provider.addDraftAttachments([att]);
      provider.setDraftPrompt('帮我处理附件');

      final planMsg = await provider.sendMessage(
        contextSnapshot: _sampleContext(),
        consentGranted: true,
      );
      expect(planMsg?.mode, AiChatMessageMode.plan);

      final userMsg = provider.activeMessages.firstWhere((m) => m.isUser);
      expect(provider.hasCachedAttachments(userMsg.id), isTrue);

      // Active-session retry switching plan -> chat mode reuses cached attachment
      final retried = await provider.retryMessage(
        planMsg!.id,
        forceChatMode: true,
        contextSnapshot: _sampleContext(),
        consentGranted: true,
      );
      expect(retried?.mode, AiChatMessageMode.chat);
      expect(retried?.content, '纯对话总结：第5周交图论作业');

      // Simulate app restart (new AiChatProvider without in-memory attachment cache)
      final restarted = AiChatProvider(db: ctx.db, gatewayOverride: gw);
      await restarted.init();
      await restarted.selectConversation(provider.activeConversationId!);
      final callsBeforeRestartRetry = callCount;

      final blockedRetry = await restarted.retryMessage(
        userMsg.id,
        forceChatMode: true,
        consentGranted: true,
      );
      expect(blockedRetry, isNull);
      expect(callCount, callsBeforeRestartRetry);
      expect(restarted.errorMessage, contains('重启'));
    });

    test('concurrent send guard & cancelActive on delete/switch prevent orphan DB writes', () async {
      final ctx = await _openV6InMemoryDb();
      addTearDown(ctx.raw.close);

      final firstGate = Completer<String>();
      final gw = _StubRichAiGateway(
        onCompleteRich: ({
          required systemPrompt,
          required userPrompt,
          required history,
          required images,
          required responseFormat,
          cancelToken,
          onDelta,
          onReasoningDelta,
        }) async {
          final text = await firstGate.future;
          return AiCompletionResult(content: text);
        },
      );

      final provider = AiChatProvider(db: ctx.db, gatewayOverride: gw);
      await provider.init();

      final inFlight = provider.sendMessage(
        promptOverride: '长时间任务',
        consentGranted: true,
      );
      // Let async DB setup run until awaiting gateway
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(provider.isStreaming, isTrue);
      final convId = provider.activeConversationId!;

      // Concurrent send while streaming is blocked
      final concurrent = await provider.sendMessage(
        promptOverride: '并发消息',
        consentGranted: true,
      );
      expect(concurrent, isNull);

      // Delete conversation while streaming: awaits cancelActive() first
      await provider.deleteConversation(convId);
      expect(provider.isStreaming, isFalse);
      expect(provider.activeConversationId, isNull);
      expect(await ctx.db.aiConversationExists(convId), isFalse);

      // Even if underlying gateway completes later, no orphan message is written
      firstGate.complete('迟到的回复');
      await inFlight;
      final orphanMsgs = await ctx.raw.query(
        'ai_chat_messages',
        where: 'conversation_id = ?',
        whereArgs: [convId],
      );
      expect(orphanMsgs, isEmpty);
    });

    test('immediate back-to-back sendMessage & retryMessage block concurrent execution before first await', () async {
      final ctx = await _openV6InMemoryDb();
      addTearDown(ctx.raw.close);

      final gate1 = Completer<String>();
      var gatewayCalls = 0;
      final gw = _StubRichAiGateway(
        onCompleteRich: ({
          required systemPrompt,
          required userPrompt,
          required history,
          required images,
          required responseFormat,
          cancelToken,
          onDelta,
          onReasoningDelta,
        }) async {
          gatewayCalls++;
          final text = await gate1.future;
          return AiCompletionResult(content: text);
        },
      );

      final provider = AiChatProvider(db: ctx.db, gatewayOverride: gw);
      await provider.init();

      // Immediate back-to-back sendMessage with no Future.delayed
      final f1 = provider.sendMessage(
        promptOverride: '首条消息',
        consentGranted: true,
      );
      final f2 = provider.sendMessage(
        promptOverride: '并发消息',
        consentGranted: true,
      );
      expect(provider.isStreaming, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      gate1.complete('首次回复');
      final sendResults = await Future.wait([f1, f2]);
      expect(gatewayCalls, 1);
      expect(sendResults.whereType<AiChatMessage>().length, 1);
      expect(provider.activeMessages.where((m) => m.isUser).length, 1);

      // Immediate back-to-back retryMessage with no Future.delayed
      final gate2 = Completer<String>();
      final gw2 = _StubRichAiGateway(
        onCompleteRich: ({
          required systemPrompt,
          required userPrompt,
          required history,
          required images,
          required responseFormat,
          cancelToken,
          onDelta,
          onReasoningDelta,
        }) async {
          gatewayCalls++;
          final text = await gate2.future;
          return AiCompletionResult(content: text);
        },
      );
      final provider2 = AiChatProvider(db: ctx.db, gatewayOverride: gw2);
      await provider2.init();
      await provider2.selectConversation(provider.activeConversationId!);
      final targetMsgId = provider2.activeMessages.last.id;

      final r1 = provider2.retryMessage(targetMsgId, consentGranted: true);
      final r2 = provider2.retryMessage(targetMsgId, consentGranted: true);
      expect(provider2.isStreaming, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      gate2.complete('重试回复');
      final retryResults = await Future.wait([r1, r2]);
      expect(gatewayCalls, 2);
      expect(retryResults.whereType<AiChatMessage>().length, 1);
      expect(provider2.activeMessages.last.content, '重试回复');
    });

    test('immediate startNewConversation & selectConversation abort pre-stream sendMessage cleanly', () async {
      final ctx = await _openV6InMemoryDb();
      addTearDown(ctx.raw.close);

      final existingConv = AiChatConversation(id: 'conv-existing', title: '已有对话');
      await ctx.db.upsertAiConversation(existingConv);
      await ctx.db.upsertAiMessage(
        AiChatMessage(
          id: 'existing-u1',
          conversationId: 'conv-existing',
          role: 'user',
          content: '已有问题',
        ),
      );

      final gate = Completer<String>();
      var gatewayCalls = 0;
      final gw = _StubRichAiGateway(
        onCompleteRich: ({
          required systemPrompt,
          required userPrompt,
          required history,
          required images,
          required responseFormat,
          cancelToken,
          onDelta,
          onReasoningDelta,
        }) async {
          gatewayCalls++;
          final text = await gate.future;
          return AiCompletionResult(content: text);
        },
      );

      final provider = AiChatProvider(db: ctx.db, gatewayOverride: gw);
      await provider.init();

      // 1. Immediate startNewConversation during pre-stream DB awaits
      final sendFuture = provider.sendMessage(
        promptOverride: '即将被取消的草稿',
        consentGranted: true,
      );
      await provider.startNewConversation();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      if (!gate.isCompleted) gate.complete('迟到回复');
      final cancelledRes = await sendFuture;

      expect(cancelledRes, isNull);
      expect(gatewayCalls, 0);
      expect(provider.activeConversationId, isNull);
      expect(provider.activeMessages, isEmpty);
      expect(provider.isStreaming, isFalse);

      // 2. Immediate selectConversation during pre-stream DB awaits
      final sendFuture2 = provider.sendMessage(
        promptOverride: '切换会话时取消',
        consentGranted: true,
      );
      await provider.selectConversation('conv-existing');
      final cancelledRes2 = await sendFuture2;

      expect(cancelledRes2, isNull);
      expect(gatewayCalls, 0);
      expect(provider.activeConversationId, 'conv-existing');
      expect(provider.activeMessages.map((m) => m.id), ['existing-u1']);
    });
  });
}

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/providers/ai_chat_provider.dart';
import 'package:simple_schedule/services/agent/agent_tools.dart';
import 'package:simple_schedule/services/agent/ai_agent_runner.dart';
import 'package:simple_schedule/services/agent/ai_plan_builder.dart';
import 'package:simple_schedule/services/agent/context_window_builder.dart';
import 'package:simple_schedule/services/ai_orchestrator_service.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/document_extract_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _ScriptedAgentGateway implements AgentAiGateway {
  _ScriptedAgentGateway(this.handler);

  final Future<AiCompletionResult> Function({
    required int callIndex,
    required List<AiChatTurn> messages,
    required List<AiToolDefinition> tools,
    required String? toolChoice,
    required AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  })
  handler;

  int calls = 0;

  @override
  Future<AiCompletionResult> completeAgentTurn({
    required List<AiChatTurn> messages,
    List<AiToolDefinition> tools = const [],
    String? toolChoice,
    AiResponseFormat responseFormat = AiResponseFormat.text,
    int? maxTokens,
    double temperature = 0.2,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  }) {
    final idx = calls++;
    return handler(
      callIndex: idx,
      messages: messages,
      tools: tools,
      toolChoice: toolChoice,
      cancelToken: cancelToken,
      onDelta: onDelta,
      onReasoningDelta: onReasoningDelta,
    );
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
    return completeAgentTurn(
      messages: [
        AiChatTurn(role: 'system', content: systemPrompt),
        ...history,
        AiChatTurn(role: 'user', content: userPrompt, images: images),
      ],
      responseFormat: responseFormat,
      maxTokens: maxTokens,
      temperature: temperature,
      cancelToken: cancelToken,
      onDelta: onDelta,
      onReasoningDelta: onReasoningDelta,
    );
  }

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
}

Future<({Database raw, DatabaseService db})> _openV7InMemoryDb() async {
  final raw = await databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: WorkspaceDatabaseSchema.version,
      singleInstance: false,
      onConfigure: DatabaseService.onConfigure,
      onCreate: (db, _) async {
        await WorkspaceDatabaseSchema.createV5Tables(db);
        await WorkspaceDatabaseSchema.seedDefaultWorkspace(db);
        await WorkspaceDatabaseSchema.ensureAiChatTables(db);
      },
    ),
  );
  return (raw: raw, db: DatabaseService.withDatabase(raw));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('AgentToolRegistry & P1-20 Privacy Iron Rule', () {
    test('omits read-only workspace tools and blocks execution in privacy mode', () async {
      final ctx = await _openV7InMemoryDb();
      addTearDown(ctx.raw.close);

      final fullDefs = AgentToolRegistry.definitionsFor(
        includeWorkspaceContext: true,
      );
      expect(
        fullDefs.map((d) => d.name),
        [
          'query_schedule',
          'query_tasks',
          'query_study_data',
          'stage_workspace_plan',
          'generate_quizzes',
        ],
      );

      final privacyDefs = AgentToolRegistry.definitionsFor(
        includeWorkspaceContext: false,
      );
      expect(
        privacyDefs.map((d) => d.name),
        ['stage_workspace_plan', 'generate_quizzes'],
      );

      // Seed local sensitive data into DB
      await ctx.db.upsertSubject(
        Subject(
          id: 'sub-secret',
          semesterId: defaultSetId,
          name: '高等数学(一)',
          teacher: '王教授',
          colorValue: presetColors[0],
        ),
      );
      await ctx.db.upsertSubject(
        Subject(
          id: 'sub-secret-2',
          semesterId: defaultSetId,
          name: '高等数学(二)',
          teacher: '李教授',
          colorValue: presetColors[1],
        ),
      );
      await ctx.db.insertCourse(
        Course(
          id: 'slot-secret',
          subjectId: 'sub-secret',
          name: '高等数学(一)',
          day: 1,
          startPeriod: 1,
          duration: 2,
          room: 'SECRET_ROOM_101',
          activeWeeks: const [1, 2, 3],
          scheduleSetId: defaultSetId,
        ),
      );
      await ctx.db.upsertCourseNote(
        CourseNote(
          id: 'note-secret',
          subjectId: 'sub-secret',
          title: 'SECRET_NOTE_TITLE',
          markdown: 'SECRET_NOTE_BODY_SHOULD_NOT_LEAK',
        ),
      );
      await ctx.db.insertQuizQuestions([
        QuizQuestion(
          id: 'q-secret',
          subjectId: 'sub-secret',
          chapter: '极限',
          kind: QuizQuestionKind.single,
          stem: 'SECRET_WRONG_QUIZ_STEM',
          options: const {'A': '1', 'B': '2'},
          answer: 'A',
        ),
      ]);
      await ctx.db.recordQuizAttempt(questionId: 'q-secret', correct: false);

      final gw = _ScriptedAgentGateway(({
        required callIndex,
        required messages,
        required tools,
        required toolChoice,
        required cancelToken,
        onDelta,
        onReasoningDelta,
      }) async {
        // Verify generate_quizzes does NOT receive SQLite secret note/wrong quiz
        final combinedPrompt = messages.map((m) => m.content).join('\n');
        expect(combinedPrompt, isNot(contains('SECRET_NOTE_BODY_SHOULD_NOT_LEAK')));
        expect(combinedPrompt, isNot(contains('SECRET_WRONG_QUIZ_STEM')));
        expect(combinedPrompt, contains('同轮笔记：矩阵特征值与特征向量'));
        expect(combinedPrompt, contains('附件补充：正交矩阵的逆等于其转置'));
        return AiCompletionResult(
          content: jsonEncode({
            'questions': [
              {
                'chapter': '矩阵',
                'kind': 'single',
                'stem': '特征值之和等于矩阵的什么？',
                'options': {'A': '迹', 'B': '行列式', 'C': '秩', 'D': '范数'},
                'answer': 'A',
                'explanation': '特征值之和等于矩阵的迹。',
              },
            ],
          }),
        );
      });

      final localSnap = AiContextSnapshot(
        semesterId: defaultSetId,
        semesterName: '2026秋',
        semesterStart: DateTime(2026, 9, 7),
        timeSlots: defaultTimeSlots,
        subjects: await ctx.db.getSubjectsBySemester(defaultSetId),
        courses: await ctx.db.getCoursesBySet(defaultSetId),
        pendingTasks: const [],
        now: DateTime(2026, 9, 14, 9, 0),
      );

      final att = await DocumentExtractService.extractFromBytes(
        bytes: Uint8List.fromList(utf8.encode('附件补充：正交矩阵的逆等于其转置。')),
        fileName: 'linalg_notes.md',
      );
      final privacyState = AgentRunState(
        db: ctx.db,
        gateway: gw,
        includeWorkspaceContext: false,
        contextSnapshot: localSnap,
        attachments: [att],
      );

      // Runtime executor blocks read-only tools even if model hallucinates them
      for (final toolName in AgentToolRegistry.readOnlyWorkspaceTools) {
        final rawOut = await AgentToolExecutor.execute(
          name: toolName,
          arguments: const {'scope': 'all', 'dataType': 'summary'},
          state: privacyState,
        );
        final decoded = jsonDecode(rawOut) as Map<String, dynamic>;
        expect(decoded['ok'], isFalse);
        expect(decoded['error'], 'privacy_mode_enabled');
      }

      // stage_workspace_plan builds local plan for UI, but strictly redacts disambiguation/conflicts to LLM
      final stageOut = await AgentToolExecutor.execute(
        name: AgentToolRegistry.toolStageWorkspacePlan,
        arguments: {
          'summary': '添加高数排课与笔记',
          'scheduleSlots': [
            {
              'subjectName': '高数',
              'action': 'create',
              'day': 1,
              'startPeriod': 1,
              'duration': 2,
              'room': '新教室',
              'activeWeeks': [2],
            },
          ],
          'courseNotes': [
            {
              'subjectName': '线性代数',
              'title': '矩阵重点',
              'markdown': '同轮笔记：矩阵特征值与特征向量性质总结',
            },
          ],
        },
        state: privacyState,
      );
      final stageJson = jsonDecode(stageOut) as Map<String, dynamic>;
      expect(stageJson['ok'], isTrue);
      expect(stageJson['privacyMode'], isTrue);
      expect(stageJson.containsKey('needsDisambiguation'), isFalse);
      expect(stageJson.containsKey('conflicts'), isFalse);
      expect(stageOut, isNot(contains('高等数学(一)')));
      expect(stageOut, isNot(contains('SECRET_ROOM_101')));
      expect(privacyState.stagedPlan, isNotNull);
      expect(privacyState.stagedPlan!.scheduleSlots.length, 1);

      // generate_quizzes works from sourceText + same-turn stagedPlan.courseNotes only
      final quizOut = await AgentToolExecutor.execute(
        name: AgentToolRegistry.toolGenerateQuizzes,
        arguments: {
          'subjectName': '线性代数',
          'includeWrongQuizzes': true,
          'count': 1,
        },
        state: privacyState,
      );
      final quizJson = jsonDecode(quizOut) as Map<String, dynamic>;
      expect(quizJson['ok'], isTrue);
      expect(quizJson['generatedCount'], 1);
    });
  });

  group('All 5 Native Tools (Live DB + Snapshot Fallback)', () {
    test('query_schedule, query_tasks, query_study_data return accurate live DB and fallback data', () async {
      final ctx = await _openV7InMemoryDb();
      addTearDown(ctx.raw.close);

      final semStart = DateTime(2026, 9, 7); // Week 1 Monday
      await ctx.db.upsertSemester(
        Semester(
          id: defaultSetId,
          name: '2026秋学期',
          semesterStart: semStart,
        ),
      );
      await ctx.db.upsertSubject(
        Subject(
          id: 'sub-algo',
          semesterId: defaultSetId,
          name: '数据结构与算法',
          teacher: '张老师',
          colorValue: presetColors[0],
        ),
      );
      await ctx.db.insertCourse(
        Course(
          id: 'slot-1',
          subjectId: 'sub-algo',
          name: '数据结构与算法',
          teacher: '张老师',
          room: '软件楼302',
          day: 1,
          startPeriod: 1,
          duration: 2,
          activeWeeks: const [1, 2, 3, 4],
          scheduleSetId: defaultSetId,
        ),
      );
      await ctx.db.upsertTaskEvent(
        TaskEvent(
          id: 'task-upcoming',
          semesterId: defaultSetId,
          subjectId: 'sub-algo',
          kind: TaskEventKind.ddl,
          title: '红黑树实验报告',
          dueAt: DateTime(2026, 9, 17, 23, 59),
          location: '教学平台',
        ),
      );
      await ctx.db.upsertTaskEvent(
        TaskEvent(
          id: 'task-overdue',
          semesterId: defaultSetId,
          subjectId: 'sub-algo',
          kind: TaskEventKind.ddl,
          title: '链表作业',
          dueAt: DateTime(2026, 9, 10, 23, 59),
        ),
      );
      await ctx.db.upsertCourseNote(
        CourseNote(
          id: 'note-1',
          subjectId: 'sub-algo',
          title: '图遍历笔记',
          markdown: List.filled(100, '深度优先搜索BFS和DFS对比').join(' '),
        ),
      );
      await ctx.db.insertQuizQuestions([
        QuizQuestion(
          id: 'q-1',
          subjectId: 'sub-algo',
          chapter: '图论',
          kind: QuizQuestionKind.single,
          stem: 'BFS 使用什么数据结构？',
          options: const {'A': '栈', 'B': '队列'},
          answer: 'B',
        ),
      ]);
      await ctx.db.recordQuizAttempt(questionId: 'q-1', correct: false);

      final gw = _ScriptedAgentGateway(({
        required callIndex,
        required messages,
        required tools,
        required toolChoice,
        required cancelToken,
        onDelta,
        onReasoningDelta,
      }) async => const AiCompletionResult(content: 'ok'));

      final state = AgentRunState(
        db: ctx.db,
        gateway: gw,
        includeWorkspaceContext: true,
        contextSnapshot: AiContextSnapshot(
          semesterId: defaultSetId,
          semesterName: '2026秋学期',
          semesterStart: semStart,
          timeSlots: defaultTimeSlots,
          subjects: const [],
          courses: const [],
          pendingTasks: const [],
          now: DateTime(2026, 9, 14, 10, 0), // Week 2 Monday
        ),
      );

      // 1. query_schedule (today = Week 2 Monday)
      final schedRes = jsonDecode(
        await AgentToolExecutor.execute(
          name: 'query_schedule',
          arguments: {'scope': 'today', 'includeTimeSlots': true},
          state: state,
        ),
      ) as Map<String, dynamic>;
      expect(schedRes['ok'], isTrue);
      expect(schedRes['currentTeachingWeek'], 2);
      expect((schedRes['courses'] as List).length, 1);
      expect((schedRes['courses'] as List).first['name'], '数据结构与算法');
      expect((schedRes['timeSlots'] as List).length, defaultTimeSlots.length);

      // 2. query_tasks (upcoming vs overdue)
      final upcomingRes = jsonDecode(
        await AgentToolExecutor.execute(
          name: 'query_tasks',
          arguments: {'scope': 'upcoming', 'days': 7},
          state: state,
        ),
      ) as Map<String, dynamic>;
      expect((upcomingRes['tasks'] as List).length, 1);
      expect((upcomingRes['tasks'] as List).first['id'], 'task-upcoming');
      expect((upcomingRes['tasks'] as List).first['daysRemaining'], 3);

      final overdueRes = jsonDecode(
        await AgentToolExecutor.execute(
          name: 'query_tasks',
          arguments: {'scope': 'overdue'},
          state: state,
        ),
      ) as Map<String, dynamic>;
      expect((overdueRes['tasks'] as List).length, 1);
      expect((overdueRes['tasks'] as List).first['id'], 'task-overdue');

      // 3. query_study_data (summary, notes <= 1200 chars, wrong_quizzes)
      final summaryRes = jsonDecode(
        await AgentToolExecutor.execute(
          name: 'query_study_data',
          arguments: {'dataType': 'summary'},
          state: state,
        ),
      ) as Map<String, dynamic>;
      final subjStats = (summaryRes['subjects'] as List).first as Map;
      expect(subjStats['slotCount'], 1);
      expect(subjStats['pendingTaskCount'], 2);
      expect(subjStats['noteCount'], 1);
      expect(subjStats['wrongQuizCount'], 1);

      final notesRes = jsonDecode(
        await AgentToolExecutor.execute(
          name: 'query_study_data',
          arguments: {'dataType': 'notes', 'subjectName': '数构'},
          state: state,
        ),
      ) as Map<String, dynamic>;
      final noteMd = ((notesRes['notes'] as List).first as Map)['markdown'] as String;
      expect(noteMd.length, lessThanOrEqualTo(1200));

      final wrongRes = jsonDecode(
        await AgentToolExecutor.execute(
          name: 'query_study_data',
          arguments: {'dataType': 'wrong_quizzes', 'subjectName': '数据结构与算法'},
          state: state,
        ),
      ) as Map<String, dynamic>;
      expect((wrongRes['questions'] as List).length, 1);

      // 4. Snapshot fallback when DB has no rows
      final emptyCtx = await _openV7InMemoryDb();
      addTearDown(emptyCtx.raw.close);
      final snapState = AgentRunState(
        db: emptyCtx.db,
        gateway: gw,
        includeWorkspaceContext: true,
        contextSnapshot: AiContextSnapshot(
          semesterId: defaultSetId,
          semesterName: '内存快照学期',
          semesterStart: semStart,
          timeSlots: defaultTimeSlots,
          subjects: [
            Subject(
              id: 'snap-sub',
              semesterId: defaultSetId,
              name: '编译原理',
              colorValue: presetColors[2],
            ),
          ],
          courses: [
            Course(
              id: 'snap-c1',
              subjectId: 'snap-sub',
              name: '编译原理',
              day: 1,
              startPeriod: 3,
              duration: 2,
              activeWeeks: const [1, 2],
            ),
          ],
          pendingTasks: const [],
          now: DateTime(2026, 9, 14, 10, 0),
        ),
      );
      final snapSched = jsonDecode(
        await AgentToolExecutor.execute(
          name: 'query_schedule',
          arguments: {'scope': 'today'},
          state: snapState,
        ),
      ) as Map<String, dynamic>;
      expect((snapSched['courses'] as List).first['name'], '编译原理');
    });

    test('stage_workspace_plan + generate_quizzes merge cleanly with resolutions & commit to SQLite', () async {
      final ctx = await _openV7InMemoryDb();
      addTearDown(ctx.raw.close);

      final gw = _ScriptedAgentGateway(({
        required callIndex,
        required messages,
        required tools,
        required toolChoice,
        required cancelToken,
        onDelta,
        onReasoningDelta,
      }) async {
        return AiCompletionResult(
          content: jsonEncode({
            'questions': [
              {
                'chapter': '进程管理',
                'kind': 'single',
                'stem': '${'超长题干测试' * 20}：进程和线程的根本区别是？',
                'options': {
                  'A': '调度单位',
                  'B': '资源分配基本单位',
                  'C': '堆栈大小',
                  'D': '优先级',
                },
                'answer': 'B',
                'explanation': '进程是资源分配基本单位，线程是调度基本单位。',
              },
            ],
          }),
        );
      });

      final state = AgentRunState(
        db: ctx.db,
        gateway: gw,
        includeWorkspaceContext: true,
        contextSnapshot: AiContextSnapshot(
          semesterId: defaultSetId,
          semesterName: '2026秋',
          semesterStart: DateTime(2026, 9, 7),
          timeSlots: defaultTimeSlots,
          subjects: const [],
          courses: const [],
          pendingTasks: const [],
          now: DateTime(2026, 9, 14, 10, 0),
        ),
      );

      await AgentToolExecutor.execute(
        name: 'stage_workspace_plan',
        arguments: {
          'workflowKind': 'syllabus_init',
          'summary': '初始化操作系统课程',
          'subjects': [
            {'name': '操作系统', 'teacher': '周老师'},
          ],
          'taskEvents': [
            {
              'subjectName': '操作系统',
              'kind': 'ddl',
              'title': '实验一：进程调度',
              'relativeWeek': 5,
              'relativeWeekday': 5,
              'relativeTime': '23:59',
            },
          ],
          'courseNotes': [
            {
              'subjectName': '操作系统',
              'title': '第2章 进程管理',
              'markdown': '进程是资源分配的基本单位，线程是 CPU 调度的基本单位。',
            },
          ],
        },
        state: state,
      );

      final quizToolOut = jsonDecode(
        await AgentToolExecutor.execute(
          name: 'generate_quizzes',
          arguments: {
            'subjectName': '操作系统',
            'chapterHint': '进程管理',
            'count': 1,
          },
          state: state,
        ),
      ) as Map<String, dynamic>;

      expect(quizToolOut['ok'], isTrue);
      expect(quizToolOut['generatedCount'], 1);
      final outline = (quizToolOut['questionsOutline'] as List).first as Map;
      expect((outline['stemPreview'] as String).length, lessThanOrEqualTo(80));

      final merged = state.stagedPlan!;
      expect(merged.subjects.length, 1);
      expect(merged.taskEvents.length, 1);
      expect(merged.courseNotes.length, 1);
      expect(merged.quizQuestions.length, 1);

      // Every StagedQuizQuestionOp has matching resolution & subjectId
      final quizOp = merged.quizQuestions.first;
      final res = merged.subjectResolutions.firstWhere(
        (r) => r.key == quizOp.resolutionKey,
      );
      expect(quizOp.question.subjectId, res.assignedSubjectId);

      // Standalone mergeQuizQuestionsIntoPlan for a brand-new subject also creates StagedSubjectOp
      final standalone = AiPlanBuilder.mergeQuizQuestionsIntoPlan(
        subjectName: '离散数学',
        questions: [
          QuizQuestion(
            subjectId: '__pending__',
            chapter: '命题逻辑',
            kind: QuizQuestionKind.judge,
            stem: '永真式与矛盾式互补。',
            options: const {'T': '正确', 'F': '错误'},
            answer: 'T',
          ),
        ],
        context: state.contextSnapshot!,
      );
      expect(standalone.subjectResolutions.length, 1);
      expect(standalone.subjects.length, 1);
      expect(standalone.subjects.first.isNew, isTrue);

      // Commit merged plan atomically to SQLite
      final commitRes = await ctx.db.applyAiActionPlan(merged);
      expect(commitRes.totalApplied, 4);
      final subjectsInDb = await ctx.db.getSubjectsBySemester(defaultSetId);
      expect(subjectsInDb.any((s) => s.name == '操作系统'), isTrue);
    });
  });

  group('AiAgentRunner Loop, Error Recovery, Multi-turn Memory & Compaction', () {
    test('handles invalid_tool_arguments without executing {} and recovers on next round', () async {
      final ctx = await _openV7InMemoryDb();
      addTearDown(ctx.raw.close);

      final seenToolResults = <String>[];
      final gw = _ScriptedAgentGateway(({
        required callIndex,
        required messages,
        required tools,
        required toolChoice,
        required cancelToken,
        onDelta,
        onReasoningDelta,
      }) async {
        if (callIndex == 0) {
          return const AiCompletionResult(
            content: '',
            toolCalls: [
              AiToolCall(
                id: 'call_bad_json',
                name: 'stage_workspace_plan',
                argumentsJson: '{"summary": "截断未闭合...',
              ),
            ],
          );
        }
        for (final m in messages) {
          if (m.role == 'tool') seenToolResults.add(m.content);
        }
        return const AiCompletionResult(
          content: '抱歉参数异常，我已修正说明。',
          usage: AiTokenUsage(
            promptTokens: 300,
            completionTokens: 20,
            totalTokens: 320,
          ),
        );
      });

      final provider = AiChatProvider(db: ctx.db, gatewayOverride: gw);
      await provider.init();

      final msg = await provider.sendMessage(
        promptOverride: '帮我新建任务',
        consentGranted: true,
      );
      expect(msg, isNotNull);
      expect(msg!.content, '抱歉参数异常，我已修正说明。');
      expect(seenToolResults.length, 1);
      final errPayload = jsonDecode(seenToolResults.first) as Map<String, dynamic>;
      expect(errPayload['ok'], isFalse);
      expect(errPayload['error'], 'invalid_tool_arguments');

      // Nothing staged silently as {}
      expect(msg.plan, isNull);
    });

    test('enforces maxToolRounds=6 and issues finalization call with toolChoice=none', () async {
      final ctx = await _openV7InMemoryDb();
      addTearDown(ctx.raw.close);

      String? finalToolChoice;
      final gw = _ScriptedAgentGateway(({
        required callIndex,
        required messages,
        required tools,
        required toolChoice,
        required cancelToken,
        onDelta,
        onReasoningDelta,
      }) async {
        if (callIndex < AiAgentRunner.maxToolRounds) {
          return AiCompletionResult(
            content: '',
            toolCalls: [
              AiToolCall(
                id: 'call_loop_$callIndex',
                name: 'query_tasks',
                argumentsJson: '{"scope":"upcoming"}',
              ),
            ],
            usage: const AiTokenUsage(
              promptTokens: 500,
              completionTokens: 30,
              totalTokens: 530,
            ),
          );
        }
        finalToolChoice = toolChoice;
        return const AiCompletionResult(
          content: '已达到最大工具轮次并汇总答复。',
          usage: AiTokenUsage(
            promptTokens: 900,
            completionTokens: 45,
            totalTokens: 945,
          ),
        );
      });

      final provider = AiChatProvider(db: ctx.db, gatewayOverride: gw);
      await provider.init();

      final finalMsg = await provider.sendMessage(
        promptOverride: '循环查询',
        consentGranted: true,
      );
      expect(gw.calls, AiAgentRunner.maxToolRounds + 1);
      expect(finalToolChoice, 'none');
      expect(finalMsg?.content, '已达到最大工具轮次并汇总答复。');

      // Usage recorded ONLY from the final round (945), NEVER summed across 7 rounds
      final conv = provider.activeConversation!;
      expect(conv.lastTotalTokens, 945);
      expect(conv.lastUsageSeq, finalMsg!.seq);
    });

    test('multi-turn follow-up retains questionsOutline & stagedSummary and supports /compact & auto compaction', () async {
      final ctx = await _openV7InMemoryDb();
      addTearDown(ctx.raw.close);

      final capturedPromptsOnFollowUp = <String>[];
      var convStep = 0;

      final gw = _ScriptedAgentGateway(({
        required callIndex,
        required messages,
        required tools,
        required toolChoice,
        required cancelToken,
        onDelta,
        onReasoningDelta,
      }) async {
        // Detect compaction request
        if (messages.first.content.contains('对话上下文压缩摘要助手')) {
          return const AiCompletionResult(
            content: '- 用户围绕线性代数生成了选择题，并完成了后续改难追问。',
          );
        }

        convStep++;
        if (convStep == 1) {
          return AiCompletionResult(
            content: '',
            toolCalls: [
              AiToolCall(
                id: 'call_q1',
                name: 'generate_quizzes',
                argumentsJson: jsonEncode({
                  'subjectName': '线性代数',
                  'count': 2,
                  'sourceText': '矩阵的秩与线性无关向量组的最大无关组个数一致，行列式非零等价于满秩。',
                }),
              ),
            ],
          );
        }
        if (convStep == 2) {
          // AiQuizGenerator internal call
          return AiCompletionResult(
            content: jsonEncode({
              'questions': [
                {
                  'chapter': '矩阵的秩',
                  'kind': 'single',
                  'stem': '第1题：矩阵秩的定义？',
                  'options': {'A': '非零子式最高阶数', 'B': '行数', 'C': '列数', 'D': '迹'},
                  'answer': 'A',
                  'explanation': '定义。',
                },
                {
                  'chapter': '矩阵的秩',
                  'kind': 'judge',
                  'stem': '第2题：满秩方阵行列式一定不为零。',
                  'options': {'T': '正确', 'F': '错误'},
                  'answer': 'T',
                  'explanation': '等价条件。',
                },
              ],
            }),
          );
        }
        if (convStep == 3) {
          // Verify tool_result contained compact questionsOutline
          final toolMsg = messages.lastWhere((m) => m.role == 'tool');
          expect(toolMsg.content, contains('questionsOutline'));
          expect(toolMsg.content, contains('第2题：满秩方阵行列式一定不为零'));
          return const AiCompletionResult(
            content: '已为您生成 2 道线性代数题，请审阅。',
            usage: AiTokenUsage(
              promptTokens: 300,
              completionTokens: 30,
              totalTokens: 330,
            ),
          );
        }

        // Turn 2 follow-up: check that Turn 1's questionsOutline and plan annotation are visible
        for (final m in messages) {
          capturedPromptsOnFollowUp.add(m.content);
        }
        return const AiCompletionResult(
          content: '已收到关于第2题的修改要求。',
          usage: AiTokenUsage(
            promptTokens: 4900,
            completionTokens: 100,
            totalTokens: 5000,
          ),
        );
      });

      final provider = AiChatProvider(
        db: ctx.db,
        gatewayOverride: gw,
        contextWindowLimit: 6000,
        compactionPolicy: const CompactionPolicy(
          autoCompactRatio: 0.75, // 4500 tokens
          targetPostCompactRatio: 0.55,
          keepRecentTurns: 1,
          minKeepRecentTurns: 1,
          minCompactDeltaTokens: 100,
          minNetSavingsTokens: 20,
          estimatedSummaryTokens: 20,
        ),
      );
      await provider.init();

      // /compact on empty conversation does NOT create empty conversation or pollute DB
      await provider.sendMessage(
        promptOverride: '/compact 重点保留题型',
        consentGranted: true,
      );
      expect(provider.activeConversationId, isNull);
      expect(await ctx.db.listAiConversations(), isEmpty);

      // Turn 1: generate quizzes
      await provider.sendMessage(
        promptOverride: '根据线性代数矩阵知识出 2 道题',
        consentGranted: true,
      );
      expect(provider.activeMessages.last.plan?.quizQuestions.length, 2);

      // Turn 2: follow-up referencing question 2
      await provider.sendMessage(
        promptOverride: '把第 2 题改难一点',
        consentGranted: true,
      );
      final joinedTurn2 = capturedPromptsOnFollowUp.join('\n');
      expect(joinedTurn2, contains('第2题：满秩方阵行列式一定不为零'));
      expect(joinedTurn2, contains('操作清单状态: 待用户审阅确认'));

      // Turn 3: trigger auto-compaction (usage=840 >= 750 and >= 3 turns)
      await provider.sendMessage(
        promptOverride: '再来一轮简单对话触发自动压缩，顺便确认刚才的出题结论和上下文内容足够长以便触发压缩净收益检查，这里多写一些中文字符来增加估算体积确保净节省达到阈值要求',
        consentGranted: true,
      );
      await provider.waitForBackgroundCompaction();

      expect(provider.activeCompactions.length, 1);
      expect(
        provider.activeCompactions.first.summary,
        contains('线性代数'),
      );

      // Reload conversation in a new provider instance -> restores activeCompactions & contextUsageTokens
      final reloaded = AiChatProvider(
        db: ctx.db,
        gatewayOverride: gw,
        contextWindowLimit: 6000,
      );
      await reloaded.init();
      await reloaded.selectConversation(provider.activeConversationId!);
      expect(reloaded.activeCompactions.length, 1);
      expect(reloaded.contextUsageTokens, greaterThan(0));

      // Manual /compact with focusHint on reloaded conversation works cleanly
      // First add 2 more turns so manual compaction has >= 2 active turns after previous compaction
      await reloaded.sendMessage(
        promptOverride: '第四轮提问：什么是特征值？',
        consentGranted: true,
      );
      await reloaded.sendMessage(
        promptOverride: '第五轮提问：什么是正交矩阵？',
        consentGranted: true,
      );
      await reloaded.sendMessage(
        promptOverride: '/compact 保留特征值',
        consentGranted: true,
      );
      expect(reloaded.activeCompactions.length, 2);
      // Verify '/compact' never created a user chat message
      expect(
        reloaded.activeMessages.any((m) => m.content.contains('/compact')),
        isFalse,
      );
    });

    test('retryMessage archives latest TurnGroup tail and tail-clones mid-thread TurnGroup cleanly', () async {
      final ctx = await _openV7InMemoryDb();
      addTearDown(ctx.raw.close);

      var round = 0;
      final gw = _ScriptedAgentGateway(({
        required callIndex,
        required messages,
        required tools,
        required toolChoice,
        required cancelToken,
        onDelta,
        onReasoningDelta,
      }) async {
        round++;
        if (round == 1) {
          return const AiCompletionResult(
            content: '',
            toolCalls: [
              AiToolCall(
                id: 'call_r1',
                name: 'query_schedule',
                argumentsJson: '{"scope":"today"}',
              ),
            ],
          );
        }
        return AiCompletionResult(content: '第 $round 次回复');
      });

      final provider = AiChatProvider(db: ctx.db, gatewayOverride: gw);
      await provider.init();

      // Turn 1 (with tool call + tool result + assistant)
      final a1 = await provider.sendMessage(
        promptOverride: '第一轮查课',
        consentGranted: true,
      );
      // Turn 2 (latest)
      final a2 = await provider.sendMessage(
        promptOverride: '第二轮追问',
        consentGranted: true,
      );
      final convId = provider.activeConversationId!;

      // 1. Retry latest Turn 2 -> archives Turn 2's tail and re-runs Turn 2 in place
      final retriedA2 = await provider.retryMessage(
        a2!.id,
        consentGranted: true,
      );
      expect(retriedA2, isNotNull);
      final afterLatestRetry = await ctx.db.listAiMessages(
        convId,
        includeArchived: true,
      );
      expect(afterLatestRetry.where((m) => m.id == a2.id).single.isArchived, isTrue);

      // 2. Retry earlier Turn 1 (mid-thread) -> clones Turn 1 user msg at tail MAX(seq)+1, keeps Turn 1 & 2 intact
      final retriedA1 = await provider.retryMessage(
        a1!.id,
        consentGranted: true,
      );
      expect(retriedA1, isNotNull);
      final activeAfterMidRetry = await ctx.db.listAiMessages(convId);
      final userMsgs = activeAfterMidRetry.where((m) => m.isUser).toList();
      expect(userMsgs.length, 3);
      expect(userMsgs.last.content, '第一轮查课');
      expect(userMsgs.last.seq, greaterThan(retriedA2!.seq));

      // Verify sanitized turns remain 100% valid for API
      final turns = ContextWindowBuilder.groupIntoTurns(activeAfterMidRetry);
      final sanitized = ContextWindowBuilder.sanitizeTurnsForApi(turns);
      expect(sanitized.length, 3);
    });

    test('deleteConversation & dispose cleanly cancel in-flight background compaction without DB errors', () async {
      final ctx = await _openV7InMemoryDb();
      addTearDown(ctx.raw.close);

      final compactionStarted = Completer<void>();
      final compactionGate = Completer<void>();

      final gw = _ScriptedAgentGateway(({
        required callIndex,
        required messages,
        required tools,
        required toolChoice,
        required cancelToken,
        onDelta,
        onReasoningDelta,
      }) async {
        if (messages.first.content.contains('对话上下文压缩摘要助手')) {
          if (!compactionStarted.isCompleted) compactionStarted.complete();
          cancelToken?.addCancelListener(() {
            if (!compactionGate.isCompleted) compactionGate.complete();
          });
          await compactionGate.future;
          return const AiCompletionResult(content: '迟到摘要');
        }
        return const AiCompletionResult(
          content: '回复正文足够长用于满足测试',
          usage: AiTokenUsage(
            promptTokens: 4900,
            completionTokens: 100,
            totalTokens: 5000,
          ),
        );
      });

      final provider = AiChatProvider(
        db: ctx.db,
        gatewayOverride: gw,
        contextWindowLimit: 6000,
        compactionPolicy: const CompactionPolicy(
          autoCompactRatio: 0.75,
          targetPostCompactRatio: 0.55,
          keepRecentTurns: 1,
          minKeepRecentTurns: 1,
          minCompactDeltaTokens: 100,
          minNetSavingsTokens: 10,
          estimatedSummaryTokens: 10,
        ),
      );
      await provider.init();

      await provider.sendMessage(
        promptOverride: '轮次一：足够长的输入内容确保可以触发压缩收益计算阈值测试，补充额外中文内容',
        consentGranted: true,
      );
      await provider.sendMessage(
        promptOverride: '轮次二：足够长的输入内容确保可以触发压缩收益计算阈值测试，补充额外中文内容',
        consentGranted: true,
      );
      await provider.sendMessage(
        promptOverride: '轮次三：触发后台压缩',
        consentGranted: true,
      );

      await compactionStarted.future;
      final convId = provider.activeConversationId!;
      await provider.deleteConversation(convId);
      await provider.waitForBackgroundCompaction();
      expect(await ctx.db.aiConversationExists(convId), isFalse);
      expect(await ctx.db.listAiCompactions(convId), isEmpty);
      provider.dispose();
    });
  });
}

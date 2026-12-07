import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/ai/ai_chat_models.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/ai/ai_chat_page.dart';
import 'package:simple_schedule/pages/course_detail_sheet.dart';
import 'package:simple_schedule/pages/desktop/desktop_settings_view.dart';
import 'package:simple_schedule/pages/home_page.dart';
import 'package:simple_schedule/pages/settings/ocr_config_section.dart';
import 'package:simple_schedule/providers/ai_chat_provider.dart';
import 'package:simple_schedule/providers/cloud_sync_provider.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/agent/context_window_builder.dart';
import 'package:simple_schedule/services/ai_gateway_service.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/document_extract_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:simple_schedule/widgets/quick_ai_overlay.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestScheduleProvider extends ScheduleProvider {
  _TestScheduleProvider({required this.semesterId});
  final String semesterId;

  @override
  bool get initialized => true;

  @override
  String get activeSetId => semesterId;

  @override
  List<Course> get courses => const [];

  @override
  Future<void> loadData() async {
    notifyListeners();
  }
}

class _DelayedGateway implements RichAiGateway {
  _DelayedGateway(this.gate);
  final Completer<String> gate;
  int calls = 0;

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
    final text = await gate.future;
    return text;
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
  }) async {
    calls++;
    final text = await gate.future;
    return AiCompletionResult(content: text);
  }
}

class _ProbeAgentGateway implements AgentAiGateway {
  _ProbeAgentGateway(this.responses);
  final List<AiCompletionResult> responses;
  int _index = 0;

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
  }) async {
    final res = responses[_index.clamp(0, responses.length - 1)];
    _index++;
    if (res.content.isNotEmpty) {
      onDelta?.call(res.content);
    }
    return res;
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

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('R1 Typography Audit Probes on Windows', () {
    testWidgets(
      'SegmentedButton in OcrConfigSection & DesktopSettingsView and CourseDetailBottomSheet inherit Inter + NotoSansSC typography',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final raw = await tester.runAsync(() async {
          return databaseFactoryFfi.openDatabase(
            inMemoryDatabasePath,
            options: OpenDatabaseOptions(
              version: WorkspaceDatabaseSchema.version,
              singleInstance: false,
              onConfigure: DatabaseService.onConfigure,
              onCreate: DatabaseService.onCreate,
            ),
          );
        });
        final db = DatabaseService.withDatabase(raw!);
        final settings = SettingsProvider();
        await tester.runAsync(() => settings.init());
        final schedule = _TestScheduleProvider(semesterId: defaultSetId);
        final workspace = WorkspaceProvider(db: db);
        await tester.runAsync(() => workspace.syncSemester(defaultSetId));
        final cloud = CloudSyncProvider(db: db);
        await tester.runAsync(
          () => cloud.init(supabaseUrl: '', supabaseAnonKey: ''),
        );

        try {
          tester.view.physicalSize = const Size(1280, 800);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
                ChangeNotifierProvider<WorkspaceProvider>.value(
                  value: workspace,
                ),
                ChangeNotifierProvider<SettingsProvider>.value(value: settings),
                ChangeNotifierProvider<CloudSyncProvider>.value(value: cloud),
              ],
              child: MaterialApp(
                theme: buildLightTheme(settings.seedColor),
                home: Scaffold(
                  body: DesktopSettingsView(
                    initialTab: DesktopSettingsTab.ai,
                    onClose: () {},
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final segFinder = find.byType(SegmentedButton<AiRouteMode>);
          expect(segFinder, findsOneWidget);
          final segStyle = DefaultTextStyle.of(
            tester.element(find.text('自备 Key')),
          ).style;
          expect(segStyle.fontFamily, equals('Inter'));
          expect(segStyle.fontFamilyFallback, contains('NotoSansSC'));

          // CourseDetailBottomSheet
          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
                ChangeNotifierProvider<WorkspaceProvider>.value(
                  value: workspace,
                ),
              ],
              child: MaterialApp(
                theme: buildLightTheme(settings.seedColor),
                home: Scaffold(
                  body: CourseDetailBottomSheet(
                    course: Course(
                      id: 'c1',
                      name: '高等数学 A',
                      day: 1,
                      startPeriod: 1,
                      duration: 2,
                      room: 'A101',
                      activeWeeks: const [1, 2],
                      colorValue: presetColors[0],
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final courseTitleStyle = DefaultTextStyle.of(
            tester.element(find.text('高等数学 A')),
          ).style;
          expect(courseTitleStyle.fontFamily, equals('Inter'));
          expect(courseTitleStyle.fontFamilyFallback, contains('NotoSansSC'));
        } finally {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          workspace.dispose();
          schedule.dispose();
          settings.dispose();
          cloud.dispose();
          await tester.runAsync(raw.close);
        }
      },
    );
  });

  group('R2 Challenger Probes: extractJsonPayload & SSE & Orchestrator', () {
    test('Probe 1: nested json/code fences inside markdown field', () {
      const raw = '''
```json
{
  "workflowKind": "notes_to_quiz",
  "summary": "嵌套代码块测试",
  "courseNotes": [
    {
      "subjectName": "算法",
      "title": "JSON 与 Python 示例",
      "markdown": "示例1：\\n```json\\n{\\"inner\\": 1}\\n```\\n示例2：\\n```python\\nprint(1)\\n```"
    }
  ]
}
```
''';
      final extracted = UnifiedAiGateway.extractJsonPayload(raw);
      final decoded = jsonDecode(extracted) as Map<String, dynamic>;
      expect(decoded['summary'], '嵌套代码块测试');
      expect((decoded['courseNotes'] as List).length, 1);
    });

    test('Probe 2 (BUG): prose with [tag] or {note} before ```json fence', () {
      const raw = '''
以下是 [错题复盘] 规划结果（参考 {v3}）：
```json
{
  "workflowKind": "wrong_quiz_review",
  "summary": "成功提取真实 JSON"
}
```
''';
      final extracted = UnifiedAiGateway.extractJsonPayload(raw);
      final decoded = jsonDecode(extracted);
      expect(decoded, isA<Map<String, dynamic>>());
      expect((decoded as Map)['summary'], '成功提取真实 JSON');
    });

    test('Probe 3 (BUG): multiple code blocks where first fence is non-JSON example with braces', () {
      const raw = '''
参考代码结构如下：
```python
def f():
    return {"not_the_plan": True}
```
真实结构化输出如下：
```json
{
  "workflowKind": "wrong_quiz_review",
  "summary": "真实规划"
}
```
''';
      final extracted = UnifiedAiGateway.extractJsonPayload(raw);
      final decoded = jsonDecode(extracted) as Map<String, dynamic>;
      expect(decoded['workflowKind'], 'wrong_quiz_review');
      expect(decoded['summary'], '真实规划');
    });

    test('Probe 4 (BUG): orphan closing </think> without opening <think>', () {
      const raw = '''
先分析一下用户需求 {"draft": true}，准备输出。
</think>
{"workflowKind": "wrong_quiz_review", "summary": "正文 JSON"}
''';
      final extracted = UnifiedAiGateway.extractJsonPayload(raw);
      final decoded = jsonDecode(extracted) as Map<String, dynamic>;
      expect(decoded['summary'], '正文 JSON');
    });

    test('Probe 5: unclosed <think> containing pseudo-JSON before real JSON is absent vs present', () {
      const unclosed = '<think>分析 {"pseudo": 1}';
      final extUnclosed = UnifiedAiGateway.extractJsonPayload(unclosed);
      expect(jsonDecode(extUnclosed), {'pseudo': 1});

      const closedPlusUnclosed =
          '<think>{"a":1}</think>\n{"workflowKind":"general","summary":"ok"}\n<think>trailing';
      final ext2 = UnifiedAiGateway.extractJsonPayload(closedPlusUnclosed);
      expect((jsonDecode(ext2) as Map)['summary'], 'ok');
    });

    test('Probe 6: LaTeX formulas & Unicode/Chinese quotes inside JSON strings decode cleanly', () {
      const raw = r'''
{
  "workflowKind": "notes_to_quiz",
  "summary": "“微积分”与‘线性代数’公式：\frac{1}{2} + \alpha + \textbf{x} + \sqrt{x}\n下一行\\反斜杠",
  "courseNotes": [
    {
      "subjectName": "高数",
      "title": "积分公式",
      "markdown": "公式：$\frac{1}{2} + \alpha + \textbf{x} + \sqrt{x}$"
    }
  ]
}
''';
      final extracted = UnifiedAiGateway.extractJsonPayload(raw);
      final decoded = jsonDecode(extracted) as Map<String, dynamic>;
      expect(decoded['summary'], contains('“微积分”'));
      expect(decoded['summary'], contains(r'\alpha'));
      expect(decoded['summary'], contains(r'\sqrt{x}'));
      expect((decoded['courseNotes'] as List).length, 1);
    });

    test('Probe 7: SSE chunks split mid-UTF8 and mid-JSON-line', () async {
      final fullSse = [
        'data: {"choices":[{"delta":{"reasoning_content":"深度思考：先看错题"}}]}\n\n',
        'data: {"choices":[{"delta":{"content":"{\\"summary\\": \\"中文分片测试\\""}}]}\n\n',
        'data: {"choices":[{"delta":{"content":", \\"ok\\": true}"},"finish_reason":"stop"}]}\n\n',
        'data: [DONE]\n\n',
      ].join();
      final bytes = utf8.encode(fullSse);

      Stream<List<int>> splitChunks() async* {
        for (var i = 0; i < bytes.length; i += 3) {
          final end = (i + 3 < bytes.length) ? i + 3 : bytes.length;
          yield bytes.sublist(i, end);
        }
      }

      final client = MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          splitChunks(),
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.deepseek.com',
          apiKey: 'sk-test',
          modelName: 'deepseek-flash',
        ),
        client: client,
      );

      final deltas = <String>[];
      final reasoning = <String>[];
      final res = await gateway.completeRich(
        systemPrompt: 'sys',
        userPrompt: 'usr',
        onDelta: deltas.add,
        onReasoningDelta: reasoning.add,
      );

      expect(reasoning.join(), '深度思考：先看错题');
      expect(res.content, '{"summary": "中文分片测试", "ok": true}');
      expect(res.finishReason, 'stop');
      expect(jsonDecode(res.content), {'summary': '中文分片测试', 'ok': true});
    });

    test('Probe 8 (BUG): SSE stream with malformed UTF-8 bytes leaks FormatException instead of AiGatewayException', () async {
      final client = MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          Stream.fromIterable([
            utf8.encode('data: {"choices":[{"delta":{"content":"hi"}}]}\n\n'),
            <int>[0xFF, 0xFE, 0xFD],
          ]),
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.deepseek.com',
          apiKey: 'sk-test',
          modelName: 'deepseek-flash',
        ),
        client: client,
      );

      await expectLater(
        () => gateway.completeRich(
          systemPrompt: 'sys',
          userPrompt: 'usr',
          onDelta: (_) {},
        ),
        throwsA(isA<AiGatewayException>()),
      );
    });
  });

  group('R3 Concurrency Probes: AiChatProvider race conditions', () {
    test('Probe 9 (BUG): back-to-back unawaited sendMessage calls bypass concurrency guard during pre-stream DB awaits', () async {
      final raw = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: WorkspaceDatabaseSchema.version,
          singleInstance: false,
          onConfigure: DatabaseService.onConfigure,
          onCreate: DatabaseService.onCreate,
        ),
      );
      addTearDown(raw.close);
      final db = DatabaseService.withDatabase(raw);

      final gate = Completer<String>();
      final gw = _DelayedGateway(gate);
      final provider = AiChatProvider(db: db, gatewayOverride: gw);
      await provider.init();

      final f1 = provider.sendMessage(
        promptOverride: '第一条消息',
        consentGranted: true,
      );
      final f2 = provider.sendMessage(
        promptOverride: '第二条并发消息',
        consentGranted: true,
      );

      await Future<void>.delayed(const Duration(milliseconds: 50));
      gate.complete('回复');
      final results = await Future.wait([f1, f2]);

      expect(gw.calls, 1, reason: 'Second concurrent sendMessage must be blocked even during pre-stream DB awaits');
      expect(results.whereType<AiChatMessage>().length, 1);
      expect(provider.activeMessages.where((m) => m.isUser).length, 1);
    });

    test('Probe 10 (BUG): startNewConversation called immediately after unawaited sendMessage does not leak stream into new draft', () async {
      final raw = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: WorkspaceDatabaseSchema.version,
          singleInstance: false,
          onConfigure: DatabaseService.onConfigure,
          onCreate: DatabaseService.onCreate,
        ),
      );
      addTearDown(raw.close);
      final db = DatabaseService.withDatabase(raw);

      final gate = Completer<String>();
      final gw = _DelayedGateway(gate);
      final provider = AiChatProvider(db: db, gatewayOverride: gw);
      await provider.init();

      final sendFuture = provider.sendMessage(
        promptOverride: '旧会话消息',
        consentGranted: true,
      );
      // User immediately clicks New Chat before pre-stream DB awaits settle
      await provider.startNewConversation();

      await Future<void>.delayed(const Duration(milliseconds: 50));
      gate.complete('迟到的回复');
      await sendFuture;

      expect(provider.activeConversationId, isNull);
      expect(provider.activeMessages, isEmpty);
    });
  });

  group('R5 Layout Probes: 380x800 + textScaler(1.3) + viewInsets(bottom: 300)', () {
    testWidgets(
      'Probe 11: AiChatPage (empty, populated plan+table+code+error, drawer) & QuickAiCommandOverlay (with plan/error) & OcrConfigSection at 380x800, 1.3x text, 300px keyboard',
      (tester) async {
        final res = await tester.runAsync(() async {
          SharedPreferences.setMockInitialValues({});
          final raw = await databaseFactoryFfi.openDatabase(
            inMemoryDatabasePath,
            options: OpenDatabaseOptions(
              version: WorkspaceDatabaseSchema.version,
              singleInstance: false,
              onConfigure: DatabaseService.onConfigure,
              onCreate: DatabaseService.onCreate,
            ),
          );
          final db = DatabaseService.withDatabase(raw);
          final settings = SettingsProvider();
          await settings.init();
          await settings.setAiDataConsent(settings.aiRouteMode, true);
          final schedule = _TestScheduleProvider(semesterId: defaultSetId);
          final workspace = WorkspaceProvider(db: db);
          await workspace.syncSemester(defaultSetId);
          final cloud = CloudSyncProvider(db: db);
          await cloud.init(supabaseUrl: '', supabaseAnonKey: '');

          final conv = AiChatConversation(
            id: 'conv-380',
            title: '380dp 极限窄屏与大字号测试会话标题非常长用于检测省略号',
          );
          await db.upsertAiConversation(conv);
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'u-1',
              conversationId: conv.id,
              role: 'user',
              mode: AiChatMessageMode.plan,
              content: '帮我整理第9周调课和代码表',
              attachments: const [
                AiChatAttachmentMeta(
                  id: 'a1',
                  name: '非常长的附件文件名_数据结构与算法课程大纲_2026秋季版.pdf',
                  kind: AiAttachmentKind.document,
                ),
              ],
            ),
          );
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'a-md',
              conversationId: conv.id,
              role: 'assistant',
              mode: AiChatMessageMode.chat,
              reasoningContent: '分析表格和代码块的排版宽度',
              content: '''
# 算法复杂度对比
| 算法 | 时间复杂度 | 空间复杂度 | 稳定性 |
| --- | --- | --- | --- |
| 快速排序 | O(n log n) | O(log n) | 不稳定 |
| 归并排序 | O(n log n) | O(n) | 稳定 |

```python
def quicksort_very_long_function_name_for_380dp_overflow_check(array_input):
    return sorted(array_input)
```
''',
            ),
          );
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'a-plan',
              conversationId: conv.id,
              role: 'assistant',
              mode: AiChatMessageMode.plan,
              content: '已提取调课与任务',
              plan: AiActionPlan(
                workflowKind: AiWorkflowKind.noticeScheduleDdl,
                summary: '调课与考试提取（极限字号测试）',
                activeSemesterId: defaultSetId,
                activeSemesterName: '我的课表',
                subjectResolutions: [
                  AiSubjectResolution(
                    key: '高数',
                    proposedName: '高数',
                    proposedColorValue: presetColors[0],
                    assignedSubjectId: 's-1',
                    isAmbiguous: true,
                    createNew: true,
                    candidates: const [
                      AiSubjectCandidate(
                        subjectId: 's-1',
                        name: '高等数学(一)微积分基础',
                        colorValue: 0xFFC6613F,
                        score: 0.85,
                      ),
                    ],
                  ),
                ],
                scheduleSlots: [
                  StagedScheduleSlotOp(
                    id: 'sl-1',
                    slotId: 'sl-new-1',
                    resolutionKey: '高数',
                    subjectId: 's-1',
                    subjectName: '高等数学(一)微积分基础',
                    day: 3,
                    startPeriod: 1,
                    duration: 2,
                    room: '教二305多媒体大教室',
                    activeWeeks: const [9],
                    isReschedule: true,
                    beforeSummary: '原：周一 1-2节 教一101（第1-16周）',
                    conflictWarning: '与大学物理实验存在部分周次冲突',
                  ),
                ],
                courseNotes: [
                  StagedCourseNoteOp(
                    id: 'n-1',
                    note: CourseNote(
                      id: 'note-1',
                      subjectId: 's-1',
                      title: '极限与导数核心笔记',
                      markdown: '```dart\nfinal x = 1;\n```',
                      isPinned: true,
                    ),
                    resolutionKey: '高数',
                    subjectName: '高等数学',
                  ),
                ],
              ),
              commitStatus: AiChatCommitStatus.pending,
            ),
          );
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'a-err',
              conversationId: conv.id,
              role: 'assistant',
              mode: AiChatMessageMode.plan,
              content: '',
              errorMessage: 'AI 规划响应不是有效 JSON，请点击「重试」或精简输入',
              errorDetail: 'finish_reason=stop | raw={"broken": true',
            ),
          );

          final chat = AiChatProvider(db: db);
          await chat.init();
          await chat.selectConversation(conv.id);

          return (
            raw: raw,
            db: db,
            settings: settings,
            schedule: schedule,
            workspace: workspace,
            cloud: cloud,
            chat: chat,
          );
        });
        final env = res!;

        tester.view.physicalSize = const Size(380, 800);
        tester.view.devicePixelRatio = 1.0;

        final errors = <FlutterErrorDetails>[];
        final oldOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          errors.add(details);
          oldOnError?.call(details);
        };

        try {
          // 1. Populated AiChatPage at 380x800 + 1.3x textScaler + 300px keyboard
          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<ScheduleProvider>.value(value: env.schedule),
                ChangeNotifierProvider<WorkspaceProvider>.value(value: env.workspace),
                ChangeNotifierProvider<SettingsProvider>.value(value: env.settings),
                ChangeNotifierProvider<CloudSyncProvider>.value(value: env.cloud),
                ChangeNotifierProvider<AiChatProvider>.value(value: env.chat),
              ],
              child: MaterialApp(
                theme: buildLightTheme(env.settings.seedColor),
                builder: (context, child) {
                  final mq = MediaQuery.of(context);
                  return MediaQuery(
                    data: mq.copyWith(
                      size: const Size(380, 800),
                      textScaler: const TextScaler.linear(1.3),
                      viewInsets: const EdgeInsets.only(bottom: 300),
                    ),
                    child: child!,
                  );
                },
                home: Scaffold(
                  body: AiChatPage(
                    dbOverride: env.db,
                    onOpenAiSettings: () {},
                    onOpenSubject: (_) {},
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(errors, isEmpty, reason: 'AiChatPage populated thread overflowed: $errors');

          // Open Drawer at 380x800 + 1.3x textScaler
          await tester.tap(find.byTooltip('历史对话'));
          await tester.pumpAndSettle();
          expect(errors, isEmpty, reason: 'AiChatPage drawer overflowed: $errors');

          // Close drawer & switch to empty canvas
          Navigator.of(tester.element(find.byKey(const Key('ai_chat_sidebar')))).pop();
          await tester.pumpAndSettle();
          await env.chat.startNewConversation();
          await tester.pumpAndSettle();
          expect(errors, isEmpty, reason: 'AiChatPage empty canvas overflowed: $errors');

          // 2. QuickAiCommandOverlay via HomePage at 380x800 + 1.3x + 300px keyboard + stage_workspace_plan tool call
          final planGw = _ProbeAgentGateway([
            AiCompletionResult(
              content: '',
              toolCalls: [
                AiToolCall(
                  id: 'call-probe-11',
                  name: 'stage_workspace_plan',
                  argumentsJson: jsonEncode({
                    'workflowKind': 'notice_schedule_ddl',
                    'summary': '已提取 1 条高数 DDL（380dp 1.3x 溢出校验）',
                    'taskEvents': [
                      {
                        'subjectName': '高数',
                        'kind': 'ddl',
                        'title': '高数第四章作业提交',
                        'dueAt': '2026-12-10 23:59',
                      },
                    ],
                  }),
                ),
              ],
            ),
            const AiCompletionResult(
              content: '已为您提取高数第四章作业截止日期，请审阅后处理。',
            ),
          ]);
          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<ScheduleProvider>.value(value: env.schedule),
                ChangeNotifierProvider<WorkspaceProvider>.value(value: env.workspace),
                ChangeNotifierProvider<SettingsProvider>.value(value: env.settings),
                ChangeNotifierProvider<CloudSyncProvider>.value(value: env.cloud),
                ChangeNotifierProvider<AiChatProvider>.value(value: env.chat),
              ],
              child: MaterialApp(
                theme: buildLightTheme(env.settings.seedColor),
                builder: (context, child) {
                  final mq = MediaQuery.of(context);
                  return MediaQuery(
                    data: mq.copyWith(
                      size: const Size(380, 800),
                      textScaler: const TextScaler.linear(1.3),
                      viewInsets: const EdgeInsets.only(bottom: 300),
                    ),
                    child: child!,
                  );
                },
                home: HomePage(dbOverride: env.db, gatewayOverride: planGw),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const Key('quick_ai_fab')));
          await tester.pumpAndSettle();
          expect(find.byType(QuickAiCommandOverlay), findsOneWidget);
          await tester.enterText(find.byKey(const Key('quick_ai_input')), '周五交作业');
          await tester.tap(find.byKey(const Key('quick_ai_send_btn')));
          for (var i = 0; i < 40; i++) {
            await tester.pump(const Duration(milliseconds: 30));
            if (!env.chat.isStreaming &&
                find.textContaining('确认写入').evaluate().isNotEmpty) {
              break;
            }
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
          }
          await tester.pumpAndSettle();
          expect(find.textContaining('确认写入'), findsOneWidget);
          expect(errors, isEmpty, reason: 'QuickAiCommandOverlay overflowed: $errors');

          // 3. OcrConfigSection at 380x800 + 1.3x + 300px keyboard
          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<ScheduleProvider>.value(value: env.schedule),
                ChangeNotifierProvider<WorkspaceProvider>.value(value: env.workspace),
                ChangeNotifierProvider<SettingsProvider>.value(value: env.settings),
                ChangeNotifierProvider<CloudSyncProvider>.value(value: env.cloud),
              ],
              child: MaterialApp(
                theme: buildLightTheme(env.settings.seedColor),
                builder: (context, child) {
                  final mq = MediaQuery.of(context);
                  return MediaQuery(
                    data: mq.copyWith(
                      size: const Size(380, 800),
                      textScaler: const TextScaler.linear(1.3),
                      viewInsets: const EdgeInsets.only(bottom: 300),
                    ),
                    child: child!,
                  );
                },
                home: Scaffold(
                  body: ListView(
                    padding: const EdgeInsets.all(16),
                    children: const [OcrConfigSection()],
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(errors, isEmpty, reason: 'OcrConfigSection overflowed: $errors');
        } finally {
          FlutterError.onError = oldOnError;
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          env.chat.dispose();
          env.workspace.dispose();
          env.schedule.dispose();
          env.settings.dispose();
          env.cloud.dispose();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.runAsync(env.raw.close);
        }
      },
    );
  });

  group('Stage 2 Agent Harness Challenger Probes (Gate 2)', () {
    test('Probe 12 (BUG): post-compaction contextUsageTokens must drop below pre-compaction lastTotalTokens and avoid thrashing', () async {
      final raw = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: WorkspaceDatabaseSchema.version,
          singleInstance: false,
          onConfigure: DatabaseService.onConfigure,
          onCreate: DatabaseService.onCreate,
        ),
      );
      addTearDown(raw.close);
      final db = DatabaseService.withDatabase(raw);

      var compactionCount = 0;
      var turnIndex = 0;
      final gw = _ProbeAgentGateway([]);

      // Custom gateway that simulates:
      // - Turns 1..3 returning usage totalTokens=5000 (crossing 75% of 6000 = 4500)
      // - Compaction call returning a short summary
      // - Turn 4 returning NO usage (e.g. stream_options fallback / legacy provider)
      final customGw = _CallbackAgentGateway((messages, tools, toolChoice, onDelta, onReasoningDelta) async {
        if (messages.first.content.contains('对话上下文压缩摘要助手')) {
          compactionCount++;
          return const AiCompletionResult(content: '- 早期对话已压缩摘要');
        }
        turnIndex++;
        if (turnIndex <= 3) {
          return AiCompletionResult(
            content: '第 $turnIndex 轮回答',
            usage: const AiTokenUsage(
              promptTokens: 4800,
              completionTokens: 200,
              totalTokens: 5000,
            ),
          );
        }
        // Turn 4 returns null usage (simulating provider without usage)
        return const AiCompletionResult(content: '第 4 轮无 usage 回答');
      });
      // keep gw referenced
      expect(gw, isNotNull);

      final provider = AiChatProvider(
        db: db,
        gatewayOverride: customGw,
        contextWindowLimit: 6000,
        compactionPolicy: const CompactionPolicy(
          autoCompactRatio: 0.75, // 4500
          targetPostCompactRatio: 0.55,
          keepRecentTurns: 1,
          minKeepRecentTurns: 1,
          minCompactDeltaTokens: 200,
          minNetSavingsTokens: 50,
          estimatedSummaryTokens: 20,
        ),
      );
      await provider.init();

      await provider.sendMessage(
        promptOverride: '第一轮较长问题用于累积足够多可压缩净收益，包含足够汉字以超过阈值' * 4,
        consentGranted: true,
      );
      await provider.sendMessage(
        promptOverride: '第二轮较长问题用于累积足够多可压缩净收益，包含足够汉字以超过阈值' * 4,
        consentGranted: true,
      );
      await provider.sendMessage(
        promptOverride: '第三轮触发自动压缩',
        consentGranted: true,
      );
      await provider.waitForBackgroundCompaction();

      expect(compactionCount, 1);
      expect(provider.activeCompactions.length, 1);
      // BUG check: After compacting Turns 1..2 (compactedThroughSeq < lastUsageSeq),
      // contextUsageTokens MUST drop well below pre-compaction 5000!
      expect(
        provider.contextUsageTokens,
        lessThan(4500),
        reason: 'contextUsageTokens stayed stuck at pre-compaction lastTotalTokens=${provider.contextUsageTokens}',
      );

      // Turn 4 (short message, no usage returned): must NOT thrash into a 2nd compaction!
      await provider.sendMessage(
        promptOverride: '第四轮短提问',
        consentGranted: true,
      );
      await provider.waitForBackgroundCompaction();
      expect(
        compactionCount,
        1,
        reason: 'Auto-compaction thrashed on Turn 4 because stale lastTotalTokens was not invalidated by compaction',
      );
      provider.dispose();
    });

    test('Probe 13 (BUG): non-SSE JSON tool_call omitting id must not break TurnGroup validation', () async {
      final client = MockClient((request) async {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'finish_reason': 'tool_calls',
                  'message': {
                    'content': null,
                    'tool_calls': [
                      {
                        'type': 'function',
                        'function': {
                          'name': 'query_schedule',
                          'arguments': '{"scope":"today"}',
                        },
                      },
                    ],
                  },
                },
              ],
            }),
          ),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.deepseek.com',
          apiKey: 'sk-test',
          modelName: 'deepseek-chat',
        ),
        client: client,
      );

      final result = await gateway.completeAgentTurn(
        messages: const [AiChatTurn(role: 'user', content: '今天有什么课')],
      );
      expect(result.toolCalls.length, 1);
      expect(
        result.toolCalls.first.id.trim().isNotEmpty,
        isTrue,
        reason: 'Non-SSE _parseToolCallsList left id empty while SSE synthesizes call_fallback_0, causing TurnGroup to be dropped!',
      );
    });

    test('Probe 14: stream_options fallback is strictly blocked once onReasoningDelta has emitted', () async {
      var requestCount = 0;
      final client = MockClient.streaming((request, bodyStream) async {
        requestCount++;
        final sse = [
          'data: {"choices":[{"delta":{"reasoning_content":"先思考一下"}}]}\n\n',
          'data: {"error":{"message":"stream_options is not supported"}}\n\n',
        ].join();
        return http.StreamedResponse(
          Stream.value(utf8.encode(sse)),
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.deepseek.com',
          apiKey: 'sk-test',
          modelName: 'deepseek-reasoner',
        ),
        client: client,
      );

      final reasoning = <String>[];
      await expectLater(
        () => gateway.completeAgentTurn(
          messages: const [AiChatTurn(role: 'user', content: 'hi')],
          onDelta: (_) {},
          onReasoningDelta: reasoning.add,
        ),
        throwsA(isA<AiGatewayException>()),
      );
      expect(requestCount, 1);
      expect(reasoning.join(), '先思考一下');
    });

    testWidgets(
      'Probe 15: 380dp + 1.3x + 300px keyboard with full AiPlanPreviewCard (all 5 entity kinds, committed+undo) and QuickAiCommandOverlay streaming pills & committed state',
      (tester) async {
        final raw = await tester.runAsync(() async {
          SharedPreferences.setMockInitialValues({});
          return databaseFactoryFfi.openDatabase(
            inMemoryDatabasePath,
            options: OpenDatabaseOptions(
              version: WorkspaceDatabaseSchema.version,
              singleInstance: false,
              onConfigure: DatabaseService.onConfigure,
              onCreate: DatabaseService.onCreate,
            ),
          );
        });
        final db = DatabaseService.withDatabase(raw!);
        final settings = SettingsProvider();
        await tester.runAsync(() => settings.init());
        await tester.runAsync(
          () => settings.setAiDataConsent(settings.aiRouteMode, true),
        );
        final schedule = _TestScheduleProvider(semesterId: defaultSetId);
        final workspace = WorkspaceProvider(db: db);
        await tester.runAsync(() => workspace.syncSemester(defaultSetId));
        final cloud = CloudSyncProvider(db: db);
        await tester.runAsync(
          () => cloud.init(supabaseUrl: '', supabaseAnonKey: ''),
        );

        final streamGate = Completer<AiCompletionResult>();
        final gw = _CallbackAgentGateway((
          messages,
          tools,
          toolChoice,
          onDelta,
          onReasoningDelta,
        ) async {
          if (messages.last.role == 'user') {
            return const AiCompletionResult(
              content: '',
              toolCalls: [
                AiToolCall(
                  id: 'tc-long-1',
                  name: 'generate_quizzes',
                  argumentsJson: '{"subjectName":"数据结构与算法分析及高级应用课程"}',
                ),
              ],
            );
          }
          onDelta?.call('正在汇总出题结果与课程知识点…');
          return streamGate.future;
        });

        final chat = AiChatProvider(db: db, gatewayOverride: gw);
        await tester.runAsync(() => chat.init());

        await tester.runAsync(() async {
          final conv = AiChatConversation(id: 'conv-full-card', title: '全量卡片');
          await db.upsertAiConversation(conv);
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'u-fc',
              conversationId: conv.id,
              role: 'user',
              content: '整理完整学习计划',
            ),
          );
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'a-fc',
              conversationId: conv.id,
              role: 'assistant',
              mode: AiChatMessageMode.plan,
              content: '已为您整理全模块学习计划。',
              commitStatus: AiChatCommitStatus.committed,
              plan: AiActionPlan(
                workflowKind: AiWorkflowKind.syllabusInit,
                summary: '全模块测试计划',
                activeSemesterId: defaultSetId,
                activeSemesterName: '2026年秋季学期超长课表名称测试',
                subjects: [
                  StagedSubjectOp(
                    id: 'sub-op-1',
                    resolutionKey: 'alg',
                    subjectId: 'sub-1',
                    semesterId: defaultSetId,
                    name: '数据结构与算法分析',
                    teacher: '张教授',
                    colorValue: presetColors[0],
                    isNew: true,
                    sourceFile: 'syllabus_2026_fall_final_v2.pdf',
                  ),
                ],
                scheduleSlots: [
                  StagedScheduleSlotOp(
                    id: 'slot-op-1',
                    slotId: 'sl-1',
                    resolutionKey: 'alg',
                    subjectId: 'sub-1',
                    subjectName: '数据结构与算法分析',
                    day: 2,
                    startPeriod: 3,
                    duration: 2,
                    room: '逸夫楼阶梯教室302',
                    activeWeeks: const [1, 2, 3, 4],
                  ),
                ],
                taskEvents: [
                  StagedTaskEventOp(
                    id: 'task-op-1',
                    resolutionKey: 'alg',
                    subjectName: '数据结构与算法分析',
                    isPossibleDuplicate: true,
                    event: TaskEvent(
                      id: 't-fc-1',
                      semesterId: defaultSetId,
                      subjectId: 'sub-1',
                      title: '红黑树与B+树综合实验报告提交',
                      kind: TaskEventKind.exam,
                      dueAt: DateTime(2026, 12, 20, 14, 30),
                      location: '计算机学院实验中心机房A204',
                    ),
                  ),
                ],
                courseNotes: [
                  StagedCourseNoteOp(
                    id: 'note-op-1',
                    resolutionKey: 'alg',
                    subjectName: '数据结构与算法分析',
                    note: CourseNote(
                      id: 'cn-1',
                      subjectId: 'sub-1',
                      title: '第4章 平衡查找树核心性质归纳与旋转操作对比',
                      markdown: 'AVL 与红黑树对比。',
                      isPinned: true,
                    ),
                  ),
                ],
                quizQuestions: [
                  StagedQuizQuestionOp(
                    id: 'quiz-op-1',
                    resolutionKey: 'alg',
                    subjectName: '数据结构与算法分析',
                    question: QuizQuestion(
                      id: 'qq-1',
                      subjectId: 'sub-1',
                      chapter: '平衡树与索引结构专题',
                      kind: QuizQuestionKind.single,
                      stem: '红黑树插入后的旋转次数最多为几次？',
                      options: const {'A': '1次', 'B': '2次', 'C': '3次', 'D': 'O(log n)次'},
                      answer: 'B',
                    ),
                  ),
                ],
              ),
            ),
          );
          await chat.selectConversation(conv.id);
        });

        tester.view.physicalSize = const Size(380, 800);
        tester.view.devicePixelRatio = 1.0;

        final errors = <FlutterErrorDetails>[];
        final oldOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          errors.add(details);
          oldOnError?.call(details);
        };

        try {
          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
                ChangeNotifierProvider<WorkspaceProvider>.value(value: workspace),
                ChangeNotifierProvider<SettingsProvider>.value(value: settings),
                ChangeNotifierProvider<CloudSyncProvider>.value(value: cloud),
                ChangeNotifierProvider<AiChatProvider>.value(value: chat),
              ],
              child: MaterialApp(
                theme: buildLightTheme(settings.seedColor),
                builder: (context, child) {
                  final mq = MediaQuery.of(context);
                  return MediaQuery(
                    data: mq.copyWith(
                      size: const Size(380, 800),
                      textScaler: const TextScaler.linear(1.3),
                      viewInsets: const EdgeInsets.only(bottom: 300),
                    ),
                    child: child!,
                  );
                },
                home: Scaffold(
                  body: AiChatPage(
                    dbOverride: db,
                    gatewayOverride: gw,
                    onOpenSubject: (_) {},
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(errors, isEmpty, reason: 'AiChatPage full committed plan card overflowed: $errors');

          // QuickAiCommandOverlay streaming with long contextLabel + long tool pill
          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
                ChangeNotifierProvider<WorkspaceProvider>.value(value: workspace),
                ChangeNotifierProvider<SettingsProvider>.value(value: settings),
                ChangeNotifierProvider<CloudSyncProvider>.value(value: cloud),
                ChangeNotifierProvider<AiChatProvider>.value(value: chat),
              ],
              child: MaterialApp(
                theme: buildLightTheme(settings.seedColor),
                builder: (context, child) {
                  final mq = MediaQuery.of(context);
                  return MediaQuery(
                    data: mq.copyWith(
                      size: const Size(380, 800),
                      textScaler: const TextScaler.linear(1.3),
                      viewInsets: const EdgeInsets.only(bottom: 300),
                    ),
                    child: child!,
                  );
                },
                home: Scaffold(
                  body: QuickAiCommandOverlay(
                    contextLabel: '当前页：课程空间 · 数据结构与算法分析及高级应用',
                    gatewayOverride: gw,
                    dbOverride: db,
                    onClose: () {},
                    onJumpToFullAi: () {},
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.enterText(find.byKey(const Key('quick_ai_input')), '出题');
          await tester.tap(find.byKey(const Key('quick_ai_send_btn')));
          for (var i = 0; i < 30; i++) {
            await tester.pump(const Duration(milliseconds: 30));
            if (chat.isStreaming && chat.streamingText.isNotEmpty) break;
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
          }
          await tester.pump();
          expect(errors, isEmpty, reason: 'QuickAiCommandOverlay streaming overflowed: $errors');

          streamGate.complete(const AiCompletionResult(content: '出题完成'));
          for (var i = 0; i < 30; i++) {
            await tester.pump(const Duration(milliseconds: 30));
            if (!chat.isStreaming) break;
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
          }
          await tester.pumpAndSettle();
          expect(errors, isEmpty, reason: 'QuickAiCommandOverlay settled overflowed: $errors');
        } finally {
          FlutterError.onError = oldOnError;
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          chat.dispose();
          workspace.dispose();
          schedule.dispose();
          settings.dispose();
          cloud.dispose();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.runAsync(raw.close);
        }
      },
    );
  });
}

class _CallbackAgentGateway implements AgentAiGateway {
  _CallbackAgentGateway(this._fn);

  final Future<AiCompletionResult> Function(
    List<AiChatTurn> messages,
    List<AiToolDefinition> tools,
    String? toolChoice,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  ) _fn;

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
  }) => _fn(messages, tools, toolChoice, onDelta, onReasoningDelta);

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
  }) => completeAgentTurn(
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
    final r = await completeRich(
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      cancelToken: cancelToken,
      onDelta: onDelta,
    );
    return r.content;
  }
}

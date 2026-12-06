import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/ai/ai_chat_models.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/ai/ai_chat_page.dart';
import 'package:simple_schedule/pages/home_page.dart';
import 'package:simple_schedule/providers/ai_chat_provider.dart';
import 'package:simple_schedule/providers/cloud_sync_provider.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/agent/context_window_builder.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/document_extract_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:simple_schedule/widgets/ai_chat/ai_markdown_body.dart';
import 'package:simple_schedule/widgets/ai_chat/ai_plan_preview_card.dart';
import 'package:simple_schedule/widgets/desktop_window_bar.dart';
import 'package:simple_schedule/widgets/quick_ai_overlay.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestScheduleProvider extends ScheduleProvider {
  _TestScheduleProvider({required this.semesterId});

  final String semesterId;
  int loadDataCalls = 0;

  @override
  bool get initialized => true;

  @override
  String get activeSetId => semesterId;

  @override
  List<Course> get courses => const [];

  @override
  Future<void> loadData() async {
    loadDataCalls++;
    notifyListeners();
  }
}

class _FakeAgentAiGateway implements AgentAiGateway {
  _FakeAgentAiGateway(this.responses, {this.onTurn});

  final List<AiCompletionResult> responses;
  final Future<AiCompletionResult> Function({
    required int callIndex,
    required List<AiChatTurn> messages,
    required List<AiToolDefinition> tools,
    required String? toolChoice,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  })?
  onTurn;
  final List<String> capturedUserPrompts = [];
  final List<List<AiChatTurn>> capturedTurnMessages = [];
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
    if (cancelToken?.isCancelled ?? false) {
      throw const AiCancelledException();
    }
    capturedTurnMessages.add(messages);
    for (final m in messages.reversed) {
      if (m.role == 'user') {
        capturedUserPrompts.add(m.content);
        break;
      }
    }
    final idx = _index++;
    if (onTurn != null) {
      return onTurn!(
        callIndex: idx,
        messages: messages,
        tools: tools,
        toolChoice: toolChoice,
        onDelta: onDelta,
        onReasoningDelta: onReasoningDelta,
      );
    }
    final res = responses[idx.clamp(0, responses.length - 1)];
    if (res.reasoningContent.isNotEmpty) {
      onReasoningDelta?.call(res.reasoningContent);
    }
    if (res.content.isNotEmpty) {
      onDelta?.call(res.content);
    }
    return res;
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
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    AiUndoHistory.instance.clear();
  });

  Future<
    ({
      Database raw,
      DatabaseService db,
      SettingsProvider settings,
      _TestScheduleProvider schedule,
      WorkspaceProvider workspace,
      CloudSyncProvider cloud,
      AiChatProvider chat,
    })
  >
  setupEnv(
    WidgetTester tester, {
    required AiGateway gateway,
    bool preConsent = true,
    Future<void> Function(DatabaseService db)? seed,
  }) async {
    final res = await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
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
      final db = DatabaseService.withDatabase(raw);
      if (seed != null) await seed(db);

      final settings = SettingsProvider();
      await settings.init();
      await settings.setAiRouteMode(AiRouteMode.customApiKey);
      await settings.setOcrApiUrl('https://api.deepseek.com/chat/completions');
      await settings.setOcrApiKey('test-key-123');
      await settings.setOcrModelName('deepseek-chat');
      if (preConsent) {
        await settings.setAiDataConsent(AiRouteMode.customApiKey, true);
      }

      final schedule = _TestScheduleProvider(semesterId: defaultSetId);
      final workspace = WorkspaceProvider(db: db);
      await workspace.syncSemester(defaultSetId);
      final cloud = CloudSyncProvider(db: db);
      await cloud.init(supabaseUrl: '', supabaseAnonKey: '');
      final chat = AiChatProvider(
        db: db,
        gatewayOverride: gateway,
        contextWindowLimit: 64000,
        compactionPolicy: const CompactionPolicy(),
      );
      await chat.init();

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
    return res!;
  }

  Widget wrapHome({
    required _TestScheduleProvider schedule,
    required WorkspaceProvider workspace,
    required SettingsProvider settings,
    required CloudSyncProvider cloud,
    required AiChatProvider chat,
    required DatabaseService db,
    required AiGateway gateway,
    EdgeInsets viewInsets = EdgeInsets.zero,
    Size? size,
  }) {
    return MultiProvider(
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
              size: size ?? mq.size,
              viewInsets: viewInsets,
            ),
            child: child!,
          );
        },
        home: HomePage(dbOverride: db, gatewayOverride: gateway),
      ),
    );
  }

  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() condition, {
    int maxSteps = 40,
  }) async {
    for (var i = 0; i < maxSteps; i++) {
      await tester.pump(const Duration(milliseconds: 30));
      if (condition()) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
    }
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Desktop (1280x800): primary nav AI Chat, collapsible sidebar, P1-20 consent, Markdown monoStyle, plan disambiguation, commit & undo',
    (tester) async {
      final gateway = _FakeAgentAiGateway([
        const AiCompletionResult(
          content:
              '当然，这里是二叉树中序遍历示例：\n```dart\nvoid inorder(Node? n) {\n  if (n == null) return;\n}\n```',
          reasoningContent: '先回顾二叉树中序遍历的递归顺序：左-根-右。',
        ),
        AiCompletionResult(
          content: '',
          toolCalls: [
            AiToolCall(
              id: 'tc-math-ddl',
              name: 'stage_workspace_plan',
              argumentsJson: jsonEncode({
                'workflowKind': 'notice_schedule_ddl',
                'summary': '已提取 1 条高数作业 DDL',
                'taskEvents': [
                  {
                    'subjectName': '高数',
                    'kind': 'ddl',
                    'title': '微积分习题四',
                    'dueAt': '2026-11-30 23:59',
                  },
                ],
              }),
            ),
          ],
        ),
        const AiCompletionResult(
          content: '已为您暂存 1 条高数作业 DDL，请先确认归属科目后再写入。',
        ),
      ]);

      final env = await setupEnv(
        tester,
        gateway: gateway,
        preConsent: false,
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

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          wrapHome(
            schedule: env.schedule,
            workspace: env.workspace,
            settings: env.settings,
            cloud: env.cloud,
            chat: env.chat,
            db: env.db,
            gateway: gateway,
          ),
        );
        await tester.pumpAndSettle();

        // 从桌面侧栏一级导航点击「AI 助手」进入主屏幕
        await tester.tap(find.text('AI 助手'));
        await tester.pumpAndSettle();

        expect(find.text('你好，有什么我能帮你的吗？'), findsOneWidget);
        expect(find.byKey(const Key('ai_chat_sidebar')), findsOneWidget);
        expect(find.text('规划落库'), findsNothing);
        expect(find.text('携带课表'), findsOneWidget);
        expect(find.byKey(const Key('ai_context_compact_pill')), findsOneWidget);

        // 折叠 & 展开历史侧栏（验证顶部折叠胶囊出现与还原）
        await tester.tap(find.byTooltip('收起历史侧栏'));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('ai_chat_sidebar')), findsNothing);
        expect(find.byKey(const Key('ai_collapsed_pill')), findsOneWidget);

        await tester.tap(find.byTooltip('展开历史侧栏'));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('ai_chat_sidebar')), findsOneWidget);

        // 普通问答：触发 P1-20 首次授权弹窗，取消则不发请求，确认则放行
        await tester.enterText(
          find.byKey(const Key('ai_chat_input')),
          '写一个二叉树中序遍历',
        );
        await tester.tap(find.byKey(const Key('ai_chat_send_btn')));
        await tester.pumpAndSettle();

        expect(find.text('AI 数据外发告知与确认'), findsOneWidget);
        await tester.tap(find.text('暂不发送'));
        await tester.pumpAndSettle();
        expect(gateway.capturedUserPrompts, isEmpty);

        await tester.tap(find.byKey(const Key('ai_chat_send_btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('知晓并授权发送'));
        await pumpUntil(
          tester,
          () =>
              !env.chat.isStreaming &&
              find.textContaining('void inorder').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(gateway.capturedUserPrompts.length, 1);
        expect(find.text('思考过程'), findsOneWidget);
        // 验证代码块使用 AppTypography.monoStyle（带 CJK 回退而非裸 monospace）
        final codeFinder = find.textContaining('void inorder');
        expect(codeFinder, findsOneWidget);
        final codeText = tester.widget<Text>(codeFinder);
        expect(codeText.style?.fontFamily, AppTypography.monoFontFamily);
        expect(
          codeText.style?.fontFamilyFallback,
          contains('Microsoft YaHei UI'),
        );

        // 切换到新对话，点击场景 chip 后发送（无需手动开启「规划落库」），验证消歧 -> 写入 -> 会话内撤销
        await tester.tap(find.byKey(const Key('ai_chat_new_btn')));
        await tester.pumpAndSettle();

        await tester.tap(find.text('通知调课 / 记 DDL'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('ai_chat_input')),
          '高数习题四 11月30日截止',
        );
        await tester.tap(find.byKey(const Key('ai_chat_send_btn')));
        await pumpUntil(
          tester,
          () =>
              !env.chat.isStreaming &&
              find.text('请先确认归属科目').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('请先确认归属科目'), findsOneWidget);
        await tester.tap(find.textContaining('已有：高等数学(二)'));
        await tester.pumpAndSettle();

        expect(find.text('确认写入 (1 项)'), findsOneWidget);
        await tester.tap(find.text('确认写入 (1 项)'));
        await pumpUntil(
          tester,
          () => find.text('撤销本次写入').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        final savedTasks = await tester.runAsync(
          () => env.db.getTaskEvents(semesterId: defaultSetId),
        );
        expect(savedTasks!.length, 1);
        expect(savedTasks.first.title, '微积分习题四');
        expect(savedTasks.first.subjectId, 's-math-2');

        // 当前会话匹配 AiUndoHistory，显示「撤销本次写入」
        expect(find.text('撤销本次写入'), findsOneWidget);
        await tester.tap(find.text('撤销本次写入'));
        await pumpUntil(
          tester,
          () => find.text('已撤销本次写入').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('已撤销本次写入'), findsOneWidget);
        final tasksAfterUndo = await tester.runAsync(
          () => env.db.getTaskEvents(semesterId: defaultSetId),
        );
        expect(tasksAfterUndo, isEmpty);

        // 验证历史侧栏分组显示了两条会话且支持搜索过滤
        expect(find.text('今天'), findsOneWidget);
        await tester.tap(find.byTooltip('搜索历史对话'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).first, '二叉树');
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pumpAndSettle();
        final sidebar = find.byKey(const Key('ai_chat_sidebar'));
        expect(
          find.descendant(of: sidebar, matching: find.text('写一个二叉树中序遍历')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: sidebar, matching: find.text('高数习题四 11月30日截止')),
          findsNothing,
        );

        // 消耗 AppToast 定时器
        await tester.pump(const Duration(seconds: 4));
        expect(tester.takeException(), isNull);
      } finally {
        tester.view.resetPhysicalSize();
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

  testWidgets(
    'Desktop drag-drop switches to AI Chat & attaches dropped file; persisted expired attachment prompts text-only retry',
    (tester) async {
      final tempDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('ai_drop_test_'),
      );
      final dropFile = File(p.join(tempDir!.path, 'syllabus.md'));
      await tester.runAsync(
        () => dropFile.writeAsString('# 操作系统大纲\n第6周提交实验一。'),
      );

      final gateway = _FakeAgentAiGateway([
        const AiCompletionResult(content: '纯文本重试回答成功'),
      ]);

      final env = await setupEnv(
        tester,
        gateway: gateway,
        seed: (db) async {
          // 预置一条重启后附件内存缓存已失效的历史消息
          final conv = AiChatConversation(
            id: 'conv-expired',
            title: '历史大纲会话',
          );
          await db.upsertAiConversation(conv);
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'msg-user-att',
              conversationId: conv.id,
              role: 'user',
              mode: AiChatMessageMode.chat,
              content: '总结重点',
              attachments: const [
                AiChatAttachmentMeta(
                  id: 'att-1',
                  name: 'old_notes.pdf',
                  kind: AiAttachmentKind.document,
                ),
              ],
            ),
          );
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'msg-asst-err',
              conversationId: conv.id,
              role: 'assistant',
              mode: AiChatMessageMode.chat,
              errorMessage: '上次请求超时',
            ),
          );
        },
      );

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          wrapHome(
            schedule: env.schedule,
            workspace: env.workspace,
            settings: env.settings,
            cloud: env.cloud,
            chat: env.chat,
            db: env.db,
            gateway: gateway,
          ),
        );
        await tester.pumpAndSettle();

        // 在周课表页模拟拖入文件 -> 自动切换至 AI 助手并附带文件
        DesktopWindowService.instance.emitDroppedFilesForTest([dropFile.path]);
        await pumpUntil(
          tester,
          () => find.text('syllabus.md').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('syllabus.md'), findsOneWidget);

        // 点击历史会话「历史大纲会话」验证附件失效后的纯文本重试
        await tester.tap(find.text('历史大纲会话'));
        await pumpUntil(
          tester,
          () => find.text('纯文本重试').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('纯文本重试'), findsOneWidget);
        await tester.tap(find.text('纯文本重试'));
        await pumpUntil(
          tester,
          () =>
              !env.chat.isStreaming &&
              find.text('纯文本重试回答成功').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('纯文本重试回答成功'), findsOneWidget);
        expect(gateway.capturedUserPrompts.last, startsWith('总结重点'));
      } finally {
        tester.view.resetPhysicalSize();
        env.chat.dispose();
        env.workspace.dispose();
        env.schedule.dispose();
        env.settings.dispose();
        env.cloud.dispose();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.runAsync(env.raw.close);
        await tester.runAsync(() => tempDir.delete(recursive: true));
      }
    },
  );

  testWidgets(
    'Narrow 380x800 + 300px soft keyboard: QuickAiCommandOverlay has zero overflow, executes in-place commit & jumps to full AI',
    (tester) async {
      final gateway = _FakeAgentAiGateway([
        AiCompletionResult(
          content: '',
          toolCalls: [
            AiToolCall(
              id: 'tc-quick-ddl',
              name: 'stage_workspace_plan',
              argumentsJson: jsonEncode({
                'workflowKind': 'notice_schedule_ddl',
                'summary': '已添加 1 条数据库 DDL',
                'taskEvents': [
                  {
                    'subjectName': '数据库系统',
                    'kind': 'ddl',
                    'title': 'ER图实验提交',
                    'dueAt': '2026-12-01 23:59',
                  },
                ],
              }),
            ),
          ],
        ),
        const AiCompletionResult(content: '已添加 1 条数据库 DDL'),
      ]);

      final env = await setupEnv(
        tester,
        gateway: gateway,
        seed: (db) async {
          await db.upsertSubject(
            Subject(
              id: 's-db',
              semesterId: defaultSetId,
              name: '数据库系统',
              colorValue: presetColors[2],
            ),
          );
        },
      );

      tester.view.physicalSize = const Size(380, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        // 先在 380x800 无键盘下验证 4 个底部导航与角落快捷 AI 按钮
        await tester.pumpWidget(
          wrapHome(
            schedule: env.schedule,
            workspace: env.workspace,
            settings: env.settings,
            cloud: env.cloud,
            chat: env.chat,
            db: env.db,
            gateway: gateway,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(NavigationBar), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(NavigationBar),
            matching: find.text('AI'),
          ),
          findsOneWidget,
        );
        expect(find.byKey(const Key('quick_ai_fab')), findsOneWidget);

        // 点击角落快捷 AI 按钮，打开页内浮层（不离开周课表页）
        await tester.tap(find.byKey(const Key('quick_ai_fab')));
        await tester.pumpAndSettle();

        expect(find.byType(QuickAiCommandOverlay), findsOneWidget);
        expect(find.text('当前页：周课表'), findsOneWidget);
        expect(find.text('智能规划'), findsNothing);
        expect(find.text('快速问答'), findsNothing);

        // 模拟 Android 300px 软键盘弹出（380x800 + viewInsets bottom 300）
        await tester.pumpWidget(
          wrapHome(
            schedule: env.schedule,
            workspace: env.workspace,
            settings: env.settings,
            cloud: env.cloud,
            chat: env.chat,
            db: env.db,
            gateway: gateway,
            viewInsets: const EdgeInsets.only(bottom: 300),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 在页内浮层直接执行明确指令并就地写入 SQLite
        await tester.enterText(
          find.byKey(const Key('quick_ai_input')),
          '数据库系统 ER图实验 12月1日截止',
        );
        await tester.tap(find.byKey(const Key('quick_ai_send_btn')));
        await pumpUntil(
          tester,
          () =>
              !env.chat.isStreaming &&
              find.text('已添加 1 条数据库 DDL').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('已添加 1 条数据库 DDL'), findsOneWidget);
        expect(find.text('确认写入 (1 项)'), findsOneWidget);
        await tester.tap(find.text('确认写入 (1 项)'));
        await pumpUntil(
          tester,
          () => find.text('已写入工作台').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('已写入工作台'), findsOneWidget);
        expect(env.workspace.tasks.any((t) => t.title == 'ER图实验提交'), isTrue);

        // 验证该快捷指令已落库进 AI 对话历史，点击「在完整 AI 中继续」直达 AI 主屏幕
        await tester.tap(find.text('在完整 AI 中继续'));
        await tester.pumpAndSettle();

        expect(find.byType(QuickAiCommandOverlay), findsNothing);
        // 跳转到 AI Tab 后，角落 FAB 隐藏，且可看到刚才在浮层发起的消息与 Drawer 历史入口
        expect(find.byKey(const Key('quick_ai_fab')), findsNothing);
        expect(find.text('数据库系统 ER图实验 12月1日截止'), findsOneWidget);

        // 打开移动端 Drawer 历史侧栏验证无溢出
        await tester.tap(find.byTooltip('历史对话'));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('ai_chat_sidebar')), findsOneWidget);

        await tester.pump(const Duration(seconds: 4));
        expect(tester.takeException(), isNull);
      } finally {
        tester.view.resetPhysicalSize();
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

  testWidgets(
    'AiChatPage Ctrl+V pastes clipboard image as attachment without swallowing normal TextField text paste',
    (tester) async {
      final gateway = _FakeAgentAiGateway(const []);
      final env = await setupEnv(tester, gateway: gateway);

      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
      );
      ClipboardImagePayload? mockImage = ClipboardImagePayload(
        bytes: pngBytes,
        mimeType: 'image/png',
        name: 'clipboard_shot.png',
      );

      // 拦截系统剪贴板 Channel，模拟有图时无文本、无图时有纯文本
      var mockPlainText = '';
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{'text': mockPlainText};
          }
          if (call.method == 'Clipboard.hasStrings') {
            return <String, dynamic>{'value': mockPlainText.isNotEmpty};
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(
                value: env.schedule,
              ),
              ChangeNotifierProvider<WorkspaceProvider>.value(
                value: env.workspace,
              ),
              ChangeNotifierProvider<SettingsProvider>.value(
                value: env.settings,
              ),
              ChangeNotifierProvider<CloudSyncProvider>.value(value: env.cloud),
              ChangeNotifierProvider<AiChatProvider>.value(value: env.chat),
            ],
            child: MaterialApp(
              theme: buildLightTheme(env.settings.seedColor),
              home: Scaffold(
                body: AiChatPage(
                  gatewayOverride: gateway,
                  dbOverride: env.db,
                  clipboardImageReader: () async => mockImage,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 聚焦输入框并按 Ctrl+V：剪贴板有图片时自动附加图片附件（无需手动开启规划模式）
        await tester.tap(find.byKey(const Key('ai_chat_input')));
        await tester.pumpAndSettle();

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await pumpUntil(
          tester,
          () => find.text('clipboard_shot.png').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('clipboard_shot.png'), findsOneWidget);

        // 切换剪贴板为纯文本（无图片），再按 Ctrl+V：TextField 正常粘贴文字且不被吞掉
        mockImage = null;
        mockPlainText = '数据结构笔记';

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await pumpUntil(
          tester,
          () => find.text('数据结构笔记').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('数据结构笔记'), findsOneWidget);
        expect(env.chat.draftPrompt, contains('数据结构笔记'));
        expect(tester.takeException(), isNull);
      } finally {
        tester.view.resetPhysicalSize();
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

  testWidgets(
    'Agent harness renders pure-query tool replies as clean Markdown (no 0-item box) and puts natural Markdown above review card when writable',
    (tester) async {
      final gateway = _FakeAgentAiGateway([
        // 第一轮：只读工具查询最近 DDL，随后返回纯 Markdown 回复（无写入项）
        AiCompletionResult(
          content: '',
          toolCalls: [
            AiToolCall(
              id: 'tc-query-tasks',
              name: 'query_tasks',
              argumentsJson: jsonEncode({'scope': 'upcoming', 'days': 10}),
            ),
          ],
        ),
        const AiCompletionResult(
          content:
              '近十天共有 **2 项**未完成 DDL：\n\n- **12-08 21:30** — 数据结构错题复盘\n- **12-09 09:00** — 数据库上机考核',
        ),
        // 第二轮：调用 stage_workspace_plan + generate_quizzes（由 stage_workspace_plan 暂存题目/课程），含实际可写入题目
        AiCompletionResult(
          content: '',
          toolCalls: [
            AiToolCall(
              id: 'tc-stage-quiz',
              name: 'stage_workspace_plan',
              argumentsJson: jsonEncode({
                'workflowKind': 'notes_to_quiz',
                'summary': '已为数据结构与算法生成 1 道复习题',
                'subjects': [
                  {'name': '数据结构与算法'},
                ],
                'courseNotes': [
                  {
                    'subjectName': '数据结构与算法',
                    'title': '排序与查找速记',
                    'markdown': '归并排序最坏时间复杂度 O(n log n)。',
                  },
                ],
              }),
            ),
          ],
        ),
        const AiCompletionResult(
          content: '以下是依据「数据结构与算法」为你创建的 **2 项待审阅内容**，请审阅：',
        ),
      ]);
      final env = await setupEnv(tester, gateway: gateway, preConsent: true);

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(
                value: env.schedule,
              ),
              ChangeNotifierProvider<WorkspaceProvider>.value(
                value: env.workspace,
              ),
              ChangeNotifierProvider<SettingsProvider>.value(
                value: env.settings,
              ),
              ChangeNotifierProvider<CloudSyncProvider>.value(value: env.cloud),
              ChangeNotifierProvider<AiChatProvider>.value(value: env.chat),
            ],
            child: MaterialApp(
              theme: buildLightTheme(env.settings.seedColor),
              home: Scaffold(
                body: AiChatPage(
                  gatewayOverride: gateway,
                  dbOverride: env.db,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 第一轮：纯查询 DDL
        await tester.enterText(
          find.byKey(const Key('ai_chat_input')),
          '最近十天内，我有什么ddl吗？',
        );
        await tester.tap(find.byKey(const Key('ai_chat_send_btn')));
        await pumpUntil(
          tester,
          () =>
              !env.chat.isStreaming &&
              find.textContaining('数据结构错题复盘').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('已查询待办/DDL'), findsOneWidget);
        expect(find.byType(AiMarkdownBody), findsOneWidget);
        expect(find.textContaining('数据结构错题复盘'), findsOneWidget);
        expect(find.textContaining('确认写入 (0 项)'), findsNothing);
        expect(find.textContaining('未能从本条输入中提取出'), findsNothing);

        // 第二轮：写入草稿（Markdown 引导文案在上，待审阅写入清单卡片在下）
        await tester.enterText(
          find.byKey(const Key('ai_chat_input')),
          '给我整理数据结构排序速记',
        );
        await tester.tap(find.byKey(const Key('ai_chat_send_btn')));
        await pumpUntil(
          tester,
          () =>
              !env.chat.isStreaming &&
              find.text('待审阅写入清单').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('已生成操作审阅清单'), findsOneWidget);
        expect(find.textContaining('以下是依据'), findsOneWidget);
        expect(find.text('待审阅写入清单'), findsOneWidget);
        expect(find.text('确认写入 (2 项)'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        tester.view.resetPhysicalSize();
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

  testWidgets(
    'AiChatPage shows live stageStatus & tool progress during streaming, aggregates tool pills without raw JSON, and renders compaction divider with scrollable full history',
    (tester) async {
      final toolRoundGate = Completer<AiCompletionResult>();
      final finalRoundGate = Completer<AiCompletionResult>();

      final gateway = _FakeAgentAiGateway(
        const [],
        onTurn: ({
          required callIndex,
          required messages,
          required tools,
          required toolChoice,
          onDelta,
          onReasoningDelta,
        }) async {
          if (callIndex == 0) {
            return AiCompletionResult(
              content: '',
              toolCalls: [
                AiToolCall(
                  id: 'tc-live-sched',
                  name: 'query_schedule',
                  argumentsJson: jsonEncode({'scope': 'today'}),
                ),
              ],
            );
          }
          if (callIndex == 1) {
            return toolRoundGate.future;
          }
          return finalRoundGate.future;
        },
      );

      final env = await setupEnv(tester, gateway: gateway, preConsent: true);
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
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
              home: Scaffold(
                body: AiChatPage(
                  gatewayOverride: gateway,
                  dbOverride: env.db,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 确认无手动「规划落库」/「出题」开关，但有「携带课表」与上下文压缩胶囊
        expect(find.text('规划落库'), findsNothing);
        expect(find.textContaining('出题 ·'), findsNothing);
        expect(find.text('携带课表'), findsOneWidget);
        expect(find.byKey(const Key('ai_context_compact_pill')), findsOneWidget);

        // 发送第一轮：观察流式期间的 stageStatus 与 activeToolCalls 进度胶囊
        await tester.enterText(
          find.byKey(const Key('ai_chat_input')),
          '今天有什么课？',
        );
        await tester.tap(find.byKey(const Key('ai_chat_send_btn')));
        await pumpUntil(
          tester,
          () =>
              env.chat.isStreaming &&
              env.chat.stageStatus == '正在综合工具结果…' &&
              env.chat.activeToolCalls.any((t) => t.isCompleted),
        );
        await tester.pump();

        expect(find.text('已查询课表'), findsWidgets);
        expect(find.text('正在综合工具结果…'), findsOneWidget);

        toolRoundGate.complete(
          const AiCompletionResult(
            content: '今天上午1-2节没有排课。',
            usage: AiTokenUsage(
              promptTokens: 320,
              completionTokens: 20,
              totalTokens: 340,
            ),
          ),
        );
        await pumpUntil(
          tester,
          () =>
              !env.chat.isStreaming &&
              find.text('今天上午1-2节没有排课。').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        // 验证 tool_result 原始 JSON 不会直接渲染为对话气泡，而是聚合为助手气泡顶部胶囊
        expect(find.textContaining('"currentWeekday"'), findsNothing);
        expect(find.text('已查询课表'), findsOneWidget);
        expect(find.text('今天上午1-2节没有排课。'), findsOneWidget);

        // 再插入一轮历史对话以便触发手动压缩（共 2 轮）
        await tester.runAsync(() async {
          final convId = env.chat.activeConversationId!;
          await env.db.upsertAiMessage(
            AiChatMessage(
              id: 'u-turn-2',
              conversationId: convId,
              role: 'user',
              content: '第二轮问题：下周有考试吗？',
            ),
          );
          await env.db.upsertAiMessage(
            AiChatMessage(
              id: 'a-turn-2',
              conversationId: convId,
              role: 'assistant',
              content: '第二轮回答：下周暂无考试。',
            ),
          );
          await env.chat.selectConversation(convId);
        });
        await tester.pumpAndSettle();

        // 通过输入 `/compact 聚焦课表` 触发手动压缩
        await tester.enterText(
          find.byKey(const Key('ai_chat_input')),
          '/compact 聚焦课表',
        );
        await tester.tap(find.byKey(const Key('ai_chat_send_btn')));
        finalRoundGate.complete(
          const AiCompletionResult(
            content: '- 已确认今天上午无课，下周暂无考试。',
          ),
        );
        await pumpUntil(
          tester,
          () => !env.chat.isCompacting && env.chat.activeCompactions.isNotEmpty,
        );
        await tester.pumpAndSettle();

        // 验证渲染了压缩分隔线，且早期第 1 轮消息仍保留在历史列表中可回看
        expect(find.text('以上对话已压缩为上下文摘要'), findsOneWidget);
        expect(find.text('今天有什么课？'), findsWidgets);
        expect(find.text('今天上午1-2节没有排课。'), findsOneWidget);
        expect(find.text('第二轮问题：下周有考试吗？'), findsOneWidget);

        // 点击一键压缩按钮（此时仅剩 1 轮未压缩，应友好提示而不崩溃）
        await tester.tap(find.byKey(const Key('ai_context_compact_pill')));
        await pumpUntil(
          tester,
          () => find.textContaining('至少需要 2 轮对话').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('至少需要 2 轮对话'), findsWidgets);

        await tester.pump(const Duration(seconds: 4));
        expect(tester.takeException(), isNull);
      } finally {
        tester.view.resetPhysicalSize();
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

  testWidgets(
    'QuickAiCommandOverlay: /compact on empty overlay does NOT create conversation; streaming tools & inline plan preview render',
    (tester) async {
      final streamGate = Completer<AiCompletionResult>();
      final gateway = _FakeAgentAiGateway(
        const [],
        onTurn: ({
          required callIndex,
          required messages,
          required tools,
          required toolChoice,
          onDelta,
          onReasoningDelta,
        }) async {
          if (callIndex == 0) {
            return AiCompletionResult(
              content: '',
              toolCalls: [
                AiToolCall(
                  id: 'tc-quick-plan',
                  name: 'stage_workspace_plan',
                  argumentsJson: jsonEncode({
                    'workflowKind': 'notice_schedule_ddl',
                    'summary': '已暂存操作系统实验 DDL',
                    'taskEvents': [
                      {
                        'subjectName': '操作系统',
                        'kind': 'ddl',
                        'title': '实验二进程调度报告',
                        'dueAt': '2026-12-15 23:59',
                      },
                    ],
                  }),
                ),
              ],
            );
          }
          onDelta?.call('正在生成回复正文…');
          return streamGate.future;
        },
      );
      final env = await setupEnv(tester, gateway: gateway, preConsent: true);

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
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
              home: Scaffold(
                body: QuickAiCommandOverlay(
                  contextLabel: '当前页：周课表',
                  gatewayOverride: gateway,
                  dbOverride: env.db,
                  onClose: () {},
                  onJumpToFullAi: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 确认「智能规划 / 快速问答」已移除
        expect(find.text('智能规划'), findsNothing);
        expect(find.text('快速问答'), findsNothing);

        // 空浮层输入 /compact：提示暂无可压缩的历史对话，且绝不创建空会话
        await tester.enterText(
          find.byKey(const Key('quick_ai_input')),
          '/compact',
        );
        await tester.tap(find.byKey(const Key('quick_ai_send_btn')));
        await tester.pumpAndSettle();

        expect(find.text('暂无可压缩的历史对话'), findsOneWidget);
        expect(env.chat.activeConversationId, isNull);
        expect(env.chat.conversations, isEmpty);

        // 等待 AppToast 消失，避免遮挡右下角发送按钮
        await tester.pump(const Duration(seconds: 4));
        await tester.pumpAndSettle();

        // 发送快捷指令，验证流式 stageStatus + activeToolCalls + streamingText 渲染
        await tester.enterText(
          find.byKey(const Key('quick_ai_input')),
          '记录操作系统实验二 DDL',
        );
        await tester.tap(find.byKey(const Key('quick_ai_send_btn')));
        await pumpUntil(
          tester,
          () =>
              env.chat.isStreaming &&
              env.chat.streamingText.contains('正在生成回复正文'),
        );
        await tester.pump();

        expect(find.text('已生成操作审阅清单'), findsOneWidget);
        expect(find.textContaining('正在生成回复正文'), findsOneWidget);

        streamGate.complete(
          const AiCompletionResult(content: '已暂存操作系统实验二 DDL，请审阅后处理。'),
        );
        await pumpUntil(
          tester,
          () =>
              !env.chat.isStreaming &&
              find.textContaining('确认写入').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('确认写入'), findsOneWidget);
        await tester.pump(const Duration(seconds: 4));
        expect(tester.takeException(), isNull);
      } finally {
        tester.view.resetPhysicalSize();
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

  testWidgets(
    '380dp + 1.3x TextScaler + 300px keyboard: AiChatPage & QuickAiCommandOverlay zero RenderFlex overflow with long pills, compaction divider, and plan card',
    (tester) async {
      final gateway = _FakeAgentAiGateway(const []);
      final env = await setupEnv(
        tester,
        gateway: gateway,
        preConsent: true,
        seed: (db) async {
          final conv = AiChatConversation(
            id: 'conv-narrow-13x',
            title: '极限窄屏与1.3倍字体缩放测试会话标题非常长用于检验截断效果',
            lastTotalTokens: 48000,
            lastUsageSeq: 4,
            contextWindowLimit: 64000,
          );
          await db.upsertAiConversation(conv);
          final u1 = await db.upsertAiMessage(
            AiChatMessage(
              id: 'u-narrow-1',
              conversationId: conv.id,
              role: 'user',
              content: '帮我查一下本周课表和待办 DDL',
            ),
          );
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'tc-narrow-1',
              conversationId: conv.id,
              role: 'assistant',
              entryType: AiMessageEntryType.toolCall,
              toolCalls: const [
                AiToolCall(
                  id: 'call-n1',
                  name: 'query_schedule',
                  argumentsJson: '{"scope":"week"}',
                ),
                AiToolCall(
                  id: 'call-n2',
                  name: 'query_tasks',
                  argumentsJson: '{"scope":"upcoming"}',
                ),
              ],
            ),
          );
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'tr-narrow-1',
              conversationId: conv.id,
              role: 'tool',
              entryType: AiMessageEntryType.toolResult,
              toolCallId: 'call-n1',
              toolName: 'query_schedule',
              content: '{"ok":true}',
            ),
          );
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'tr-narrow-2',
              conversationId: conv.id,
              role: 'tool',
              entryType: AiMessageEntryType.toolResult,
              toolCallId: 'call-n2',
              toolName: 'query_tasks',
              content: '{"ok":true}',
            ),
          );
          final a1 = await db.upsertAiMessage(
            AiChatMessage(
              id: 'a-narrow-1',
              conversationId: conv.id,
              role: 'assistant',
              content: '本周共有 3 门课，暂无逾期 DDL。',
              reasoningContent: '分别查询了本周课表与未来待办。',
            ),
          );
          await db.insertAiCompaction(
            AiChatCompaction(
              id: 'cmp-narrow-1',
              conversationId: conv.id,
              summary: '早期对话：已查询本周课表与待办。',
              compactedThroughSeq: a1.seq,
              sourceMessageCount: 4,
              summaryTokens: 32,
            ),
          );
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'u-narrow-2',
              conversationId: conv.id,
              role: 'user',
              content: '帮我记一个高数作业 DDL 并附带错题提示',
            ),
          );
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'a-narrow-2',
              conversationId: conv.id,
              role: 'assistant',
              mode: AiChatMessageMode.plan,
              content: '已为您暂存高数作业 DDL，请确认写入。',
              commitStatus: AiChatCommitStatus.pending,
              plan: AiActionPlan(
                workflowKind: AiWorkflowKind.noticeScheduleDdl,
                summary: '高数作业 DDL 暂存清单',
                activeSemesterId: defaultSetId,
                activeSemesterName: '我的课表',
                subjectResolutions: [
                  AiSubjectResolution(
                    key: '高数',
                    proposedName: '高等数学(一)微积分基础课程',
                    proposedColorValue: presetColors[0],
                    assignedSubjectId: 's-math-1',
                  ),
                ],
                taskEvents: [
                  StagedTaskEventOp(
                    id: 't-narrow-1',
                    resolutionKey: '高数',
                    subjectName: '高等数学(一)微积分基础课程',
                    event: TaskEvent(
                      id: 'task-n1',
                      semesterId: defaultSetId,
                      subjectId: 's-math-1',
                      title: '第三章习题提交（极限与连续）',
                      kind: TaskEventKind.ddl,
                      dueAt: DateTime(2026, 12, 18, 23, 59),
                    ),
                  ),
                ],
              ),
            ),
          );
          await db.upsertAiMessage(
            AiChatMessage(
              id: 'a-narrow-err',
              conversationId: conv.id,
              role: 'assistant',
              errorMessage: '模拟上游超时错误，用于校验窄屏错误卡片无「改为普通对话重试」且不溢出',
              errorDetail: 'timeout=30s',
            ),
          );
          // keep u1 referenced so lint stays clean
          expect(u1.seq, greaterThan(0));
        },
      );

      await tester.runAsync(() => env.chat.selectConversation('conv-narrow-13x'));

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
                  gatewayOverride: gateway,
                  dbOverride: env.db,
                  onOpenAiSettings: () {},
                  onOpenSubject: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('已查询课表'), findsOneWidget);
        expect(find.text('已查询待办/DDL'), findsOneWidget);
        expect(find.text('以上对话已压缩为上下文摘要'), findsOneWidget);
        expect(find.byKey(const Key('ai_context_compact_pill')), findsOneWidget);

        // 向下滚动列表确保懒加载的 AiPlanPreviewCard 与错误卡片在 380dp + 1.3x 下真实渲染且零溢出
        await tester.scrollUntilVisible(
          find.byType(AiPlanPreviewCard),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(find.byType(AiPlanPreviewCard), findsOneWidget);

        await tester.scrollUntilVisible(
          find.text('重试'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(find.text('改为普通对话重试'), findsNothing);
        expect(
          errors,
          isEmpty,
          reason: 'AiChatPage 380dp + 1.3x overflowed: $errors',
        );

        // QuickAiCommandOverlay with very long contextLabel at 380x800 + 1.3x + 300px keyboard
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
                body: QuickAiCommandOverlay(
                  contextLabel: '当前课程：高等数学(一)微积分与线性代数综合实训超级长名称测试溢出截断',
                  gatewayOverride: gateway,
                  dbOverride: env.db,
                  onClose: () {},
                  onJumpToFullAi: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          errors,
          isEmpty,
          reason: 'QuickAiCommandOverlay 380dp + 1.3x overflowed: $errors',
        );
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
}

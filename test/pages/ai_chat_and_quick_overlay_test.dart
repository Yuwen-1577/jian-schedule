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
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/document_extract_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:simple_schedule/widgets/ai_chat/ai_markdown_body.dart';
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

class _FakeRichAiGateway implements RichAiGateway {
  _FakeRichAiGateway(this.responses);

  final List<AiCompletionResult> responses;
  final List<String> capturedUserPrompts = [];
  final List<AiResponseFormat> capturedFormats = [];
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
    if (cancelToken?.isCancelled ?? false) {
      throw const AiCancelledException();
    }
    capturedUserPrompts.add(userPrompt);
    capturedFormats.add(responseFormat);
    final res = responses[_index.clamp(0, responses.length - 1)];
    _index++;
    if (res.reasoningContent.isNotEmpty) {
      onReasoningDelta?.call(res.reasoningContent);
    }
    if (res.content.isNotEmpty) {
      onDelta?.call(res.content);
    }
    return res;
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
      final chat = AiChatProvider(db: db, gatewayOverride: gateway);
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
      final gateway = _FakeRichAiGateway([
        const AiCompletionResult(
          content:
              '当然，这里是二叉树中序遍历示例：\n```dart\nvoid inorder(Node? n) {\n  if (n == null) return;\n}\n```',
          reasoningContent: '先回顾二叉树中序遍历的递归顺序：左-根-右。',
        ),
        AiCompletionResult(
          content: jsonEncode({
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

        // 切换到新对话并开启「规划落库」，验证消歧 -> 写入 -> 会话内撤销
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

      final gateway = _FakeRichAiGateway([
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
        expect(gateway.capturedUserPrompts.last, '总结重点');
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
      final gateway = _FakeRichAiGateway([
        AiCompletionResult(
          content: jsonEncode({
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
        const AiCompletionResult(content: '数据库范式主要消除冗余与更新异常。'),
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
      final gateway = _FakeRichAiGateway(const []);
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

        // 聚焦输入框并按 Ctrl+V：剪贴板有图片时自动附加图片附件并开启规划模式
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
        expect(env.chat.planMode, isTrue);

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
    'Plan mode renders pure-query replies as clean Markdown (no 0-item box) and puts natural Markdown above review card when writable',
    (tester) async {
      final gateway = _FakeRichAiGateway([
        // 第一轮：规划模式下用户只查询最近 DDL，无任何写入项
        AiCompletionResult(
          content: jsonEncode({
            'workflowKind': 'general',
            'reply': '近十天共有 **2 项**未完成 DDL：\n\n- **12-08 21:30** — 数据结构错题复盘\n- **12-09 09:00** — 数据库上机考核',
            'summary': '近十天共有 2 项未完成 DDL',
          }),
        ),
        // 第二轮：含实际可写入题目
        AiCompletionResult(
          content: jsonEncode({
            'workflowKind': 'notes_to_quiz',
            'reply': '以下是依据「数据结构与算法」为你创建的 **1 道题目**，请审阅：',
            'summary': '已为数据结构与算法生成 1 道复习题',
            'quizQuestions': [
              {
                'subjectName': '数据结构与算法',
                'chapter': '排序与查找',
                'kind': 'single',
                'stem': '归并排序的最坏时间复杂度是？',
                'options': {'A': 'O(n log n)', 'B': 'O(n^2)', 'C': 'O(n)', 'D': 'O(log n)'},
                'answer': 'A',
                'explanation': '归并排序始终稳定在 O(n log n)。',
              },
            ],
          }),
        ),
      ]);
      final env = await setupEnv(tester, gateway: gateway, preConsent: true);

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        env.chat.setPlanMode(true);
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
          () => !env.chat.isStreaming && env.chat.activeMessages.length == 2,
        );
        await tester.pumpAndSettle();

        expect(env.chat.activeMessages.last.plan, isNull);
        expect(find.byType(AiMarkdownBody), findsOneWidget);
        expect(find.textContaining('数据结构错题复盘'), findsOneWidget);
        expect(find.textContaining('确认写入 (0 项)'), findsNothing);
        expect(find.textContaining('未能从本条输入中提取出'), findsNothing);

        // 第二轮：出题（Markdown 引导文案在上，待审阅写入清单卡片在下）
        await tester.enterText(
          find.byKey(const Key('ai_chat_input')),
          '给我出一道数据结构排序题',
        );
        await tester.tap(find.byKey(const Key('ai_chat_send_btn')));
        await pumpUntil(
          tester,
          () => !env.chat.isStreaming && env.chat.activeMessages.length == 4,
        );
        await tester.pumpAndSettle();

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
}

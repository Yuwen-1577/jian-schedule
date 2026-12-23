import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/ai/ai_chat_models.dart';
import 'package:simple_schedule/models/ai/ai_context_snapshot.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/ai/ai_chat_page.dart';
import 'package:simple_schedule/providers/ai_chat_provider.dart';
import 'package:simple_schedule/providers/cloud_sync_provider.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/agent/agent_tools.dart';
import 'package:simple_schedule/services/agent/context_window_builder.dart';
import 'package:simple_schedule/services/agent/token_estimator.dart';
import 'package:simple_schedule/services/ai_gateway_service.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/document_extract_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:simple_schedule/widgets/ai_chat/ai_markdown_body.dart';
import 'package:simple_schedule/widgets/ai_chat/ai_plan_preview_card.dart';
import 'package:simple_schedule/widgets/ai_chat/ai_rich_block_view.dart';
import 'package:simple_schedule/widgets/quick_ai_overlay.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

Uint8List _zipEntries(Map<String, String> entries) {
  final archive = Archive();
  for (final e in entries.entries) {
    final data = utf8.encode(e.value);
    archive.addFile(ArchiveFile(e.key, data.length, data));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Future<({Database raw, DatabaseService db})> _openInMemoryDb() async {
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
  return (raw: raw, db: DatabaseService.withDatabase(raw));
}

class _StubScheduleProvider extends ScheduleProvider {
  _StubScheduleProvider({required this.semesterId});

  final String semesterId;

  @override
  bool get initialized => true;

  @override
  String get activeSetId => semesterId;

  @override
  List<Course> get courses => const [];

  @override
  Future<void> loadData() async {}
}

class _ScriptedAgentGateway implements AgentAiGateway {
  _ScriptedAgentGateway(this.onTurn);

  final Future<AiCompletionResult> Function({
    required int callIndex,
    required List<AiChatTurn> messages,
    required List<AiToolDefinition> tools,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  })
  onTurn;

  int callCount = 0;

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
    final idx = callCount++;
    return onTurn(
      callIndex: idx,
      messages: messages,
      tools: tools,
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

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AiMarkdownBody.clearParseCacheForTest();
    AiRichBlockView.clearDecodeCacheForTest();
    TokenEstimator.clearCachesForTest();
  });

  group('Perf P1 #2 — DocumentExtractService Isolate.run offloading', () {
    test('extracts PDF, DOCX, PPTX, XLSX, large text cleanly via Isolate.run and propagates XXE FormatException', () async {
      // 1. Real Syncfusion PDF inside Isolate.run
      final pdfDoc = PdfDocument();
      pdfDoc.pages.add().graphics.drawString(
        'Operating Systems Syllabus Week 6 Midterm Exam Grading 50% Final 50% Labs and Projects',
        PdfStandardFont(PdfFontFamily.helvetica, 14),
      );
      final pdfBytes = Uint8List.fromList(await pdfDoc.save());
      pdfDoc.dispose();

      final pdfAtt = await DocumentExtractService.extractFromBytes(
        bytes: pdfBytes,
        fileName: 'os_syllabus.pdf',
      );
      expect(pdfAtt.hasError, isFalse);
      expect(pdfAtt.pageCount, 1);
      expect(pdfAtt.extractedText, contains('Operating Systems Syllabus'));

      // 2. DOCX inside Isolate.run
      final docxBytes = _zipEntries({
        'word/document.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
  <w:body>
    <w:p><w:r><w:t>离散数学实验安排：第9周提交</w:t></w:r></w:p>
  </w:body>
</w:document>
''',
      });
      final docxAtt = await DocumentExtractService.extractFromBytes(
        bytes: docxBytes,
        fileName: 'discrete.docx',
      );
      expect(docxAtt.hasError, isFalse);
      expect(docxAtt.extractedText, contains('离散数学实验安排'));

      // 3. Large text file (>= 8KB) inside Isolate.run
      final largeText = '${'# 考核大纲\n期末占比60%\n'}${'背景文字 ' * 2500}';
      final txtAtt = await DocumentExtractService.extractFromBytes(
        bytes: Uint8List.fromList(utf8.encode(largeText)),
        fileName: 'large_notes.md',
        textBudgetChars: 1200,
      );
      expect(txtAtt.hasError, isFalse);
      expect(txtAtt.wasTruncated, isTrue);
      expect(txtAtt.extractedText, contains('考核大纲'));

      // 4. XXE / DTD FormatException propagated across Isolate.run
      final xxeDocx = _zipEntries({
        'word/document.xml':
            '<?xml version="1.0"?><!DOCTYPE foo [<!ENTITY xxe SYSTEM "file:///etc/passwd">]><w:document/>',
      });
      final xxeAtt = await DocumentExtractService.extractFromBytes(
        bytes: xxeDocx,
        fileName: 'evil.docx',
      );
      expect(xxeAtt.hasError, isTrue);
      expect(xxeAtt.errorMessage, contains('实体/DTD'));
    });
  });

  group('Perf P2 #9 & #10 — Plan single validation, TokenEstimator cache & O(N) compaction', () {
    test('stage_workspace_plan runs single validation pass without duplicating intra-batch conflict warnings', () async {
      final dbCtx = await _openInMemoryDb();
      addTearDown(dbCtx.raw.close);

      final gw = _ScriptedAgentGateway(({
        required callIndex,
        required messages,
        required tools,
        onDelta,
        onReasoningDelta,
      }) async => const AiCompletionResult(content: 'ok'));

      final state = AgentRunState(
        db: dbCtx.db,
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
          now: DateTime(2026, 9, 14),
        ),
      );

      await AgentToolExecutor.execute(
        name: AgentToolRegistry.toolStageWorkspacePlan,
        arguments: {
          'summary': '添加两门冲突排课',
          'scheduleSlots': [
            {
              'subjectName': '编译原理',
              'day': 2,
              'startPeriod': 1,
              'duration': 2,
              'activeWeeks': [1, 2, 3],
            },
            {
              'subjectName': '软件工程',
              'day': 2,
              'startPeriod': 1,
              'duration': 2,
              'activeWeeks': [2, 3, 4],
            },
          ],
        },
        state: state,
      );

      final slots = state.stagedPlan!.scheduleSlots;
      expect(slots.length, 2);
      expect(slots[0].conflictWarning, '与本批次「软件工程」(第2,3周)冲突');
      expect(slots[1].conflictWarning, '与本批次「编译原理」(第2,3周)冲突');
    });

    test('TokenEstimator caches static tool definitions and CompactionPolicy computes O(N) auto compaction accurately', () {
      final fullTools = AgentToolRegistry.definitionsFor(
        includeWorkspaceContext: true,
      );
      final privacyTools = AgentToolRegistry.definitionsFor(
        includeWorkspaceContext: false,
      );

      // Identical const list returned each time
      expect(
        identical(
          fullTools,
          AgentToolRegistry.definitionsFor(includeWorkspaceContext: true),
        ),
        isTrue,
      );

      final firstEstimate = TokenEstimator.estimateTools(fullTools);
      for (var i = 0; i < 40; i++) {
        expect(TokenEstimator.estimateTools(fullTools), firstEstimate);
      }
      expect(TokenEstimator.debugToolsEncodeCount, 1);

      final privacyEstimate = TokenEstimator.estimateTools(privacyTools);
      expect(privacyEstimate, lessThan(firstEstimate));
      expect(TokenEstimator.debugToolsEncodeCount, 2);

      // O(N) auto compaction across 40 turns
      final turns = <AiTurnGroup>[];
      var seq = 1;
      for (var i = 0; i < 40; i++) {
        turns.add(
          AiTurnGroup(
            userMessage: AiChatMessage(
              id: 'u-$i',
              conversationId: 'c1',
              role: 'user',
              content: '第$i轮问题：请帮我分析本周高数与操作系统课程重点' * 2,
              seq: seq++,
            ),
            tailMessages: [
              AiChatMessage(
                id: 'a-$i',
                conversationId: 'c1',
                role: 'assistant',
                content: '第$i轮回复：重点整理了微积分与进程调度核心考点' * 2,
                seq: seq++,
              ),
            ],
          ),
        );
      }

      const policy = CompactionPolicy(
        autoCompactRatio: 0.75,
        targetPostCompactRatio: 0.55,
        keepRecentTurns: 4,
        minKeepRecentTurns: 2,
        minCompactDeltaTokens: 500,
        minNetSavingsTokens: 200,
        estimatedSummaryTokens: 150,
      );
      final plan = policy.planAutoCompaction(
        activeTurns: turns,
        usage: const ContextUsageSnapshot(
          currentTokens: 9000,
          contextWindowLimit: 10000,
          tokensSinceLastCompaction: 4000,
          latestCompactionSeq: 0,
          isAnchoredToProviderUsage: false,
        ),
        baseSystemAndToolsTokens: 500,
      );
      expect(plan.shouldCompact, isTrue);
      expect(plan.turnsToCompact.length, 36);
      expect(plan.turnsToKeep.length, 4);
      final expectedCompactedTokens = plan.turnsToCompact.fold<int>(
        0,
        (sum, t) => sum + t.estimateTokens(),
      );
      expect(plan.estimatedCompactedTokens, expectedCompactedTokens);
    });
  });

  group('Perf P1 #4 — AiMarkdownBody / AiRichBlockView cache & streaming isolation', () {
    testWidgets('AiMarkdownBody hits LRU parse cache on rebuilds and AiRichBlockView caches JSON decode + collapses malformed JSON', (tester) async {
      const settledMd = '# 标题\n\n- **重点** `O(n log n)`\n\n```ui\n{"type":"stats","title":"概览","items":[{"label":"课程","value":"6"}]}\n```';

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(intToColor(presetColors[0])),
          home: const Scaffold(body: AiMarkdownBody(markdown: settledMd)),
        ),
      );
      await tester.pumpAndSettle();
      expect(AiMarkdownBody.debugParseCount, 1);
      expect(AiRichBlockView.debugDecodeCount, 1);

      // Pump identical settled markdown again -> 0 extra parses or JSON decodes!
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(intToColor(presetColors[0])),
          home: const Scaffold(
            body: Padding(
              padding: EdgeInsets.all(8),
              child: AiMarkdownBody(markdown: settledMd),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(AiMarkdownBody.debugParseCount, 1);
      expect(AiRichBlockView.debugDecodeCount, 1);

      // Streaming updates do not pollute settled LRU cache
      final cacheSizeBefore = AiMarkdownBody.debugParseCacheSize;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(intToColor(presetColors[0])),
          home: const Scaffold(
            body: AiMarkdownBody(
              markdown: '流式第一段…',
              isStreaming: true,
              selectable: false,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(AiMarkdownBody.debugParseCacheSize, cacheSizeBefore);

      // Malformed ui block shows friendly student notice with collapsible raw toggle
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(intToColor(presetColors[0])),
          home: const Scaffold(
            body: AiMarkdownBody(markdown: '```ui\n{broken_json\n```'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('此可视化卡片格式不完整，暂无法渲染'), findsOneWidget);
      expect(find.text('查看原始数据'), findsOneWidget);
      await tester.tap(find.text('查看原始数据'));
      await tester.pumpAndSettle();
      expect(find.text('收起原始数据'), findsOneWidget);
    });

    testWidgets('AiChatPage isolates streaming chunk updates without reparsing settled historical messages', (tester) async {
      final streamRelease = Completer<AiCompletionResult>();
      ValueChanged<String>? emitChunk;

      final gw = _ScriptedAgentGateway(({
        required callIndex,
        required messages,
        required tools,
        onDelta,
        onReasoningDelta,
      }) async {
        emitChunk = onDelta;
        return streamRelease.future;
      });

      final setup = (await tester.runAsync(() async {
        final handle = await _openInMemoryDb();
        await handle.db.upsertSubject(
          Subject(
            id: 'sub-compiler',
            semesterId: defaultSetId,
            name: '编译原理',
            colorValue: presetColors[0],
          ),
        );
        final settings = SettingsProvider();
        await settings.init();
        await settings.setAiRouteMode(AiRouteMode.customApiKey);
        await settings.setOcrApiUrl('https://api.deepseek.com/v1');
        await settings.setOcrApiKey('sk-stream-test');
        await settings.setOcrModelName('deepseek-chat');
        await settings.setAiDataConsent(AiRouteMode.customApiKey, true);

        final schedule = _StubScheduleProvider(semesterId: defaultSetId);
        final workspace = WorkspaceProvider(db: handle.db);
        await workspace.syncSemester(defaultSetId);
        final cloud = CloudSyncProvider(db: handle.db);
        await cloud.init(supabaseUrl: '', supabaseAnonKey: '');

        final conv = AiChatConversation(id: 'conv-stream', title: '流式隔离测试');
        await handle.db.upsertAiConversation(conv);
        await handle.db.upsertAiMessage(
          AiChatMessage(
            id: 'u-hist',
            conversationId: conv.id,
            role: 'user',
            content: '历史问题',
          ),
        );
        await handle.db.upsertAiMessage(
          AiChatMessage(
            id: 'a-hist',
            conversationId: conv.id,
            role: 'assistant',
            content: '这是**历史已定稿回复**，流式输出新消息时不应重复解析。',
          ),
        );

        final chat = AiChatProvider(db: handle.db, gatewayOverride: gw);
        await chat.init();
        await chat.selectConversation(conv.id);
        return (
          raw: handle.raw,
          db: handle.db,
          settings: settings,
          schedule: schedule,
          workspace: workspace,
          cloud: cloud,
          chat: chat,
        );
      }))!;

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: setup.schedule),
              ChangeNotifierProvider<WorkspaceProvider>.value(value: setup.workspace),
              ChangeNotifierProvider<SettingsProvider>.value(value: setup.settings),
              ChangeNotifierProvider<CloudSyncProvider>.value(value: setup.cloud),
              ChangeNotifierProvider<AiChatProvider>.value(value: setup.chat),
            ],
            child: MaterialApp(
              theme: buildLightTheme(setup.settings.seedColor),
              home: Scaffold(
                body: AiChatPage(gatewayOverride: gw, dbOverride: setup.db),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Settled historical message parsed once
        expect(AiMarkdownBody.debugParseCount, 1);

        // Typing into draft composer triggers ZERO markdown reparses
        await tester.enterText(find.byKey(const Key('ai_chat_input')), '测试流式问题');
        await tester.pump();
        expect(AiMarkdownBody.debugParseCount, 1);

        // Send and emit 5 streaming chunks
        await tester.tap(find.byKey(const Key('ai_chat_send_btn')));
        for (var i = 0; i < 20 && emitChunk == null; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
        }
        expect(emitChunk, isNotNull);

        for (var i = 1; i <= 5; i++) {
          emitChunk!('片段$i ');
          await tester.pump();
        }
        expect(find.textContaining('片段5'), findsOneWidget);
        // Only the 5 streaming chunks parsed; historical settled message stayed in cache (1 + 5 = 6)
        expect(AiMarkdownBody.debugParseCount, 6);

        streamRelease.complete(
          const AiCompletionResult(content: '片段1 片段2 片段3 片段4 片段5 完成'),
        );
        for (
          var i = 0;
          i < 40 &&
              (setup.chat.isStreaming ||
                  find.textContaining('完成').evaluate().isEmpty);
          i++
        ) {
          await tester.pump(const Duration(milliseconds: 30));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
        }
        await tester.pumpAndSettle();
        expect(find.textContaining('完成'), findsOneWidget);
      } finally {
        if (!streamRelease.isCompleted) {
          streamRelease.complete(const AiCompletionResult(content: 'done'));
        }
        tester.view.resetPhysicalSize();
        setup.chat.dispose();
        setup.workspace.dispose();
        setup.schedule.dispose();
        setup.settings.dispose();
        setup.cloud.dispose();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.runAsync(setup.raw.close);
      }
    });
  });

  group('Product P2 #9, #10, #11 — Consent order, error sanitization, retry & inline editing', () {
    test('UnifiedAiGateway sanitizes raw exceptions and classifies auth/quota errors accurately', () {
      expect(
        UnifiedAiGateway.sanitizeUserErrorMessage(
          const SocketException('Failed host lookup: api.deepseek.com'),
        ),
        '网络连接失败，请检查网络或代理设置后重试',
      );
      expect(
        UnifiedAiGateway.sanitizeUserErrorMessage(
          TimeoutException('Request timed out'),
        ),
        '请求超时，请检查网络或稍后重试',
      );
      expect(
        UnifiedAiGateway.sanitizeUserErrorMessage(
          Exception('Bad state: unexpected error\n#0 foo (file:///a.dart:1)'),
        ),
        'unexpected error',
      );

      expect(
        UnifiedAiGateway.isAuthOrQuotaErrorMessage('登录凭证已失效，请重新登录后重试'),
        isTrue,
      );
      expect(
        UnifiedAiGateway.isAuthOrQuotaErrorMessage('今日官方免费 AI 额度已用完'),
        isTrue,
      );
      expect(
        UnifiedAiGateway.isAuthOrQuotaErrorMessage('普通网络错误', statusCode: 401),
        isTrue,
      );
      expect(
        UnifiedAiGateway.isAuthOrQuotaErrorMessage('普通网络错误', statusCode: 429),
        isTrue,
      );
      expect(
        UnifiedAiGateway.isAuthOrQuotaErrorMessage('网络连接失败，请稍后重试'),
        isFalse,
      );
    });

    testWidgets('AiChatPage & QuickAiCommandOverlay check gateway readiness BEFORE AiConsentDialog and create 0 conversations', (tester) async {
      final setup = (await tester.runAsync(() async {
        final handle = await _openInMemoryDb();
        await handle.db.upsertSubject(
          Subject(
            id: 'sub-compiler',
            semesterId: defaultSetId,
            name: '编译原理',
            colorValue: presetColors[0],
          ),
        );
        final settings = SettingsProvider();
        await settings.init();
        await settings.setAiRouteMode(AiRouteMode.customApiKey);
        // Intentionally leave API key empty & preConsent false!
        await settings.setOcrApiKey('');
        final schedule = _StubScheduleProvider(semesterId: defaultSetId);
        final workspace = WorkspaceProvider(db: handle.db);
        await workspace.syncSemester(defaultSetId);
        final cloud = CloudSyncProvider(db: handle.db);
        await cloud.init(supabaseUrl: '', supabaseAnonKey: '');
        final chat = AiChatProvider(db: handle.db);
        await chat.init();
        return (
          raw: handle.raw,
          db: handle.db,
          settings: settings,
          schedule: schedule,
          workspace: workspace,
          cloud: cloud,
          chat: chat,
        );
      }))!;

      var settingsOpenedCount = 0;
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        // 1. AiChatPage: no consent dialog, no empty conversation, shows 前往 AI 设置
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: setup.schedule),
              ChangeNotifierProvider<WorkspaceProvider>.value(value: setup.workspace),
              ChangeNotifierProvider<SettingsProvider>.value(value: setup.settings),
              ChangeNotifierProvider<CloudSyncProvider>.value(value: setup.cloud),
              ChangeNotifierProvider<AiChatProvider>.value(value: setup.chat),
            ],
            child: MaterialApp(
              theme: buildLightTheme(setup.settings.seedColor),
              home: Scaffold(
                body: AiChatPage(
                  dbOverride: setup.db,
                  onOpenAiSettings: () => settingsOpenedCount++,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(find.byKey(const Key('ai_chat_input')), '帮我查课表');
        await tester.tap(find.byKey(const Key('ai_chat_send_btn')));
        await tester.pumpAndSettle();

        expect(find.text('AI 数据外发告知与确认'), findsNothing);
        expect(setup.chat.conversations, isEmpty);
        expect(find.text('前往 AI 设置'), findsOneWidget);
        await tester.tap(find.text('前往 AI 设置'));
        expect(settingsOpenedCount, 1);

        setup.chat.clearError();

        // 2. QuickAiCommandOverlay: no consent dialog, no empty conversation, shows 前往 AI 设置
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: setup.schedule),
              ChangeNotifierProvider<WorkspaceProvider>.value(value: setup.workspace),
              ChangeNotifierProvider<SettingsProvider>.value(value: setup.settings),
              ChangeNotifierProvider<CloudSyncProvider>.value(value: setup.cloud),
              ChangeNotifierProvider<AiChatProvider>.value(value: setup.chat),
            ],
            child: MaterialApp(
              theme: buildLightTheme(setup.settings.seedColor),
              home: Scaffold(
                body: QuickAiCommandOverlay(
                  contextLabel: '当前页：周课表',
                  dbOverride: setup.db,
                  onClose: () {},
                  onJumpToFullAi: () {},
                  onOpenAiSettings: () => settingsOpenedCount++,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(find.byKey(const Key('quick_ai_input')), '查一下明天课程');
        await tester.tap(find.byKey(const Key('quick_ai_send_btn')));
        await tester.pumpAndSettle();

        expect(find.text('AI 数据外发告知与确认'), findsNothing);
        expect(setup.chat.conversations, isEmpty);
        expect(find.text('前往 AI 设置'), findsOneWidget);
      } finally {
        tester.view.resetPhysicalSize();
        setup.chat.dispose();
        setup.workspace.dispose();
        setup.schedule.dispose();
        setup.settings.dispose();
        setup.cloud.dispose();
        await tester.runAsync(setup.raw.close);
      }
    });

    testWidgets('QuickAiCommandOverlay shows Retry on error, item previews before commit, and explains 0-selected plan', (tester) async {
      final gw = _ScriptedAgentGateway(({
        required callIndex,
        required messages,
        required tools,
        onDelta,
        onReasoningDelta,
      }) async {
        if (callIndex == 0) {
          throw const AiGatewayException('登录凭证已失效，请重新登录后重试', statusCode: 401);
        }
        if (callIndex == 1) {
          return AiCompletionResult(
            content: '',
            toolCalls: [
              AiToolCall(
                id: 'tc-missing-due',
                name: 'stage_workspace_plan',
                argumentsJson: jsonEncode({
                  'workflowKind': 'notice_schedule_ddl',
                  'summary': '识别到 1 条待补全截止时间的作业',
                  'taskEvents': [
                    {
                      'subjectName': '编译原理',
                      'kind': 'ddl',
                      'title': '语法分析器作业',
                    },
                  ],
                }),
              ),
            ],
          );
        }
        return const AiCompletionResult(content: '已为您整理待办，但截止时间尚未明确。');
      });

      final setup = (await tester.runAsync(() async {
        final handle = await _openInMemoryDb();
        await handle.db.upsertSubject(
          Subject(
            id: 'sub-compiler',
            semesterId: defaultSetId,
            name: '编译原理',
            colorValue: presetColors[0],
          ),
        );
        final settings = SettingsProvider();
        await settings.init();
        await settings.setAiDataConsent(AiRouteMode.customApiKey, true);
        await settings.setAiRouteMode(AiRouteMode.customApiKey);
        await settings.setOcrApiUrl('https://api.deepseek.com/v1');
        await settings.setOcrApiKey('sk-ok');
        await settings.setOcrModelName('deepseek-chat');

        final schedule = _StubScheduleProvider(semesterId: defaultSetId);
        final workspace = WorkspaceProvider(db: handle.db);
        await workspace.syncSemester(defaultSetId);
        final cloud = CloudSyncProvider(db: handle.db);
        await cloud.init(supabaseUrl: '', supabaseAnonKey: '');
        final chat = AiChatProvider(db: handle.db, gatewayOverride: gw);
        await chat.init();
        return (
          raw: handle.raw,
          db: handle.db,
          settings: settings,
          schedule: schedule,
          workspace: workspace,
          cloud: cloud,
          chat: chat,
        );
      }))!;

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: setup.schedule),
              ChangeNotifierProvider<WorkspaceProvider>.value(value: setup.workspace),
              ChangeNotifierProvider<SettingsProvider>.value(value: setup.settings),
              ChangeNotifierProvider<CloudSyncProvider>.value(value: setup.cloud),
              ChangeNotifierProvider<AiChatProvider>.value(value: setup.chat),
            ],
            child: MaterialApp(
              theme: buildLightTheme(setup.settings.seedColor),
              home: Scaffold(
                body: QuickAiCommandOverlay(
                  contextLabel: '当前页：今日工作台',
                  gatewayOverride: gw,
                  dbOverride: setup.db,
                  onClose: () {},
                  onJumpToFullAi: () {},
                  onOpenAiSettings: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('quick_ai_input')),
          '记录编译原理语法分析器作业',
        );
        await tester.tap(find.byKey(const Key('quick_ai_send_btn')));
        for (var i = 0; i < 30 && find.text('重试').evaluate().isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 30));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
        }
        await tester.pumpAndSettle();

        // Both Retry and 前往 AI 设置 shown for expired login error
        expect(find.text('重试'), findsOneWidget);
        expect(find.text('前往 AI 设置'), findsOneWidget);

        // Tap Retry -> succeeds with a 0-selected plan (missing dueAt) showing item preview + clear explanation
        await tester.tap(find.text('重试'));
        for (var i = 0; i < 30 && find.text('去完整 AI 核对').evaluate().isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 30));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
        }
        await tester.pumpAndSettle();

        expect(find.textContaining('[DDL] 编译原理 · 语法分析器作业'), findsOneWidget);
        expect(find.textContaining('0 项可直接写入'), findsOneWidget);
        expect(find.text('去完整 AI 核对'), findsOneWidget);
      } finally {
        tester.view.resetPhysicalSize();
        setup.chat.dispose();
        setup.workspace.dispose();
        setup.schedule.dispose();
        setup.settings.dispose();
        setup.cloud.dispose();
        await tester.runAsync(setup.raw.close);
      }
    });

    testWidgets('AiPlanPreviewCard unlocks invalid schedule slot via inline edit dialog', (tester) async {
      final slotOp = StagedScheduleSlotOp(
        id: 'slot-missing-weeks',
        slotId: 'sl-1',
        resolutionKey: 'os',
        subjectId: 'sub-os',
        subjectName: '操作系统',
        day: 3,
        startPeriod: 3,
        duration: 2,
        room: '教二 201',
        activeWeeks: const [],
        selected: false,
        validationWarning: '缺少明确上课周次，请核对后再勾选',
      );
      final plan = AiActionPlan(
        workflowKind: AiWorkflowKind.noticeScheduleDdl,
        summary: '操作系统排课',
        activeSemesterId: defaultSetId,
        activeSemesterName: '2026秋',
        scheduleSlots: [slotOp],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(intToColor(presetColors[0])),
          home: Scaffold(
            body: SingleChildScrollView(
              child: AiPlanPreviewCard(
                plan: plan,
                commitStatus: AiChatCommitStatus.pending,
                onCommit: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(slotOp.isValid, isFalse);
      expect(slotOp.selected, isFalse);
      expect(find.textContaining('待修正项需先点击编辑补全'), findsOneWidget);

      await tester.tap(find.byTooltip('修改排课时间与周次'));
      await tester.pumpAndSettle();
      expect(find.text('修正排课 · 操作系统'), findsOneWidget);

      await tester.tap(find.text('确认修正'));
      await tester.pumpAndSettle();

      expect(slotOp.isValid, isTrue);
      expect(slotOp.selected, isTrue);
      expect(slotOp.activeWeeks, List.generate(16, (i) => i + 1));
      expect(find.text('确认写入 (1 项)'), findsOneWidget);
    });
  });
}

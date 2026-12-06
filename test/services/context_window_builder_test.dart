import 'package:flutter_test/flutter_test.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/ai/ai_chat_models.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/services/agent/context_window_builder.dart';
import 'package:simple_schedule/services/agent/token_estimator.dart';
import 'package:simple_schedule/services/server_contracts.dart';

void main() {
  group('TokenEstimator', () {
    test('estimates CJK (1.6) and non-CJK (0.3) with message overhead', () {
      expect(TokenEstimator.estimateText(''), 0);
      expect(TokenEstimator.estimateText('a'), 1);
      // 10 CJK chars => 16 tokens
      expect(TokenEstimator.estimateText('一二三四五六七八九十'), 16);
      // 10 ASCII chars => 3 tokens
      expect(TokenEstimator.estimateText('abcdefghij'), 3);

      final msg = AiChatMessage(
        conversationId: 'c1',
        role: 'assistant',
        entryType: AiMessageEntryType.toolCall,
        content: '',
        toolCalls: const [
          AiToolCall(
            id: 'call_1',
            name: 'query_schedule',
            argumentsJson: '{"scope":"week","week":3}',
          ),
        ],
      );
      expect(
        TokenEstimator.estimateMessage(msg),
        greaterThan(TokenEstimator.perMessageOverhead),
      );

      final baseNoTools = TokenEstimator.basePromptTokens('固定系统提示词');
      final baseWithTools = TokenEstimator.basePromptTokens('固定系统提示词', const [
        AiToolDefinition(
          name: 'query_schedule',
          description: '查询课表',
          parameters: {
            'type': 'object',
            'properties': {
              'scope': {'type': 'string'},
            },
          },
        ),
      ]);
      expect(baseWithTools, greaterThan(baseNoTools));
    });
  });

  group('ContextWindowBuilder KV Prefix Cache & Formatting', () {
    test('preserves byte-identical KV prefix across Turn 1 -> Turn 2 -> Turn 3 with immutable per-message date anchors', () {
      const systemPrompt = '你是简课表智能助手，仅使用工具读取工作台数据。';
      final day1 = DateTime(2026, 12, 6, 9, 15); // 周日
      final day2 = DateTime(2026, 12, 8, 21, 40); // 周二

      final u1 = AiChatMessage(
        id: 'u1',
        conversationId: 'conv-1',
        role: 'user',
        content: '明天有什么课？',
        seq: 1,
        createdAt: day1,
      );
      final a1 = AiChatMessage(
        id: 'a1',
        conversationId: 'conv-1',
        role: 'assistant',
        content: '周一有高等数学和操作系统。',
        seq: 2,
        createdAt: day1.add(const Duration(seconds: 5)),
      );

      final w1 = ContextWindowBuilder.build(
        systemPrompt: systemPrompt,
        messages: [u1, a1],
      );

      final u2 = AiChatMessage(
        id: 'u2',
        conversationId: 'conv-1',
        role: 'user',
        content: '后天呢？',
        seq: 3,
        createdAt: day1.add(const Duration(minutes: 2)),
      );
      final a2 = AiChatMessage(
        id: 'a2',
        conversationId: 'conv-1',
        role: 'assistant',
        content: '周二下午有计算机网络。',
        seq: 4,
        createdAt: day1.add(const Duration(minutes: 2, seconds: 4)),
      );

      final w2 = ContextWindowBuilder.build(
        systemPrompt: systemPrompt,
        messages: [u1, a1, u2, a2],
      );

      final u3 = AiChatMessage(
        id: 'u3',
        conversationId: 'conv-1',
        role: 'user',
        content: '帮我记一个周五的作业DDL',
        seq: 5,
        createdAt: day2,
      );

      final w3 = ContextWindowBuilder.build(
        systemPrompt: systemPrompt,
        messages: [u1, a1, u2, a2, u3],
      );

      // System0 + Turn 1 in w2 matches w1 byte-for-byte
      for (var i = 0; i < w1.messages.length; i++) {
        expect(w2.messages[i].role, w1.messages[i].role);
        expect(w2.messages[i].content, w1.messages[i].content);
      }
      // System0 + Turn 1 + Turn 2 in w3 matches w2 byte-for-byte even on a new day
      for (var i = 0; i < w2.messages.length; i++) {
        expect(w3.messages[i].role, w2.messages[i].role);
        expect(w3.messages[i].content, w2.messages[i].content);
      }

      // Check date anchors on user messages
      expect(w3.messages[1].content, endsWith('[发送日期: 2026-12-06 周日]'));
      expect(w3.messages[5].content, endsWith('[发送日期: 2026-12-08 周二]'));
      // Only index 0 is system
      expect(w3.messages[0].role, 'system');
      expect(w3.messages.skip(1).any((m) => m.role == 'system'), isFalse);
    });

    test('merges compaction summary solely into messages[0] and ignores legacy system entries', () {
      final compaction = AiChatCompaction(
        id: 'cmp-1',
        conversationId: 'conv-1',
        summary: '用户之前确认了高数与操作系统课程表。',
        compactedThroughSeq: 4,
        sourceMessageCount: 4,
        summaryTokens: 40,
      );
      final msgs = [
        AiChatMessage(
          id: 'old-u',
          conversationId: 'conv-1',
          role: 'user',
          content: '旧问题',
          seq: 1,
        ),
        AiChatMessage(
          id: 'old-a',
          conversationId: 'conv-1',
          role: 'assistant',
          content: '旧回答',
          seq: 4,
        ),
        AiChatMessage(
          id: 'legacy-sys',
          conversationId: 'conv-1',
          role: 'system',
          content: '不应该出现的系统消息',
          seq: 5,
        ),
        AiChatMessage(
          id: 'new-u',
          conversationId: 'conv-1',
          role: 'user',
          content: '新问题',
          seq: 6,
        ),
        AiChatMessage(
          id: 'new-a',
          conversationId: 'conv-1',
          role: 'assistant',
          content: '已为您暂存作业清单',
          seq: 7,
          commitStatus: AiChatCommitStatus.pending,
          plan: AiActionPlan(
            workflowKind: AiWorkflowKind.noticeScheduleDdl,
            summary: '新增高数作业',
            activeSemesterId: 'sem-1',
            activeSemesterName: '默认学期',
            taskEvents: [
              StagedTaskEventOp(
                id: 'op-1',
                event: TaskEvent(
                  id: 't-1',
                  semesterId: 'sem-1',
                  title: '高数作业',
                  dueAt: DateTime(2026, 12, 10, 23, 59),
                ),
              ),
            ],
          ),
        ),
      ];

      final window = ContextWindowBuilder.build(
        systemPrompt: 'STATIC_PREFIX',
        messages: msgs,
        latestCompaction: compaction,
      );

      expect(window.messages.length, 3); // system + new-u + new-a
      expect(window.messages[0].role, 'system');
      expect(window.messages[0].content, startsWith('STATIC_PREFIX\n\n---\n'));
      expect(window.messages[0].content, contains('覆盖至第 4 条记录'));
      expect(window.messages[0].content, contains('用户之前确认了高数与操作系统课程表'));
      expect(window.messages.skip(1).any((m) => m.role == 'system'), isFalse);
      expect(
        window.messages[2].content,
        contains('[操作清单状态: 待用户审阅确认（1 项）]'),
      );
    });
  });

  group('TurnGroup & sanitizeTurnsForApi', () {
    test('keeps valid multi-tool turns and mid-loop active tool turns; drops errored or broken tool groups', () {
      final msgs = [
        // Turn 1: complete multi-tool turn
        AiChatMessage(id: 'u1', conversationId: 'c', role: 'user', content: '查课表和DDL', seq: 1),
        AiChatMessage(
          id: 'tc1',
          conversationId: 'c',
          role: 'assistant',
          entryType: AiMessageEntryType.toolCall,
          toolCalls: const [
            AiToolCall(id: 'call_1', name: 'query_schedule', argumentsJson: '{"scope":"today"}'),
            AiToolCall(id: 'call_2', name: 'query_tasks', argumentsJson: '{"scope":"upcoming"}'),
          ],
          seq: 2,
        ),
        AiChatMessage(
          id: 'tr1',
          conversationId: 'c',
          role: 'tool',
          entryType: AiMessageEntryType.toolResult,
          toolCallId: 'call_1',
          toolName: 'query_schedule',
          content: '{"courses":[]}',
          seq: 3,
        ),
        AiChatMessage(
          id: 'tr2',
          conversationId: 'c',
          role: 'tool',
          entryType: AiMessageEntryType.toolResult,
          toolCallId: 'call_2',
          toolName: 'query_tasks',
          content: '{"tasks":[]}',
          seq: 4,
        ),
        AiChatMessage(id: 'a1', conversationId: 'c', role: 'assistant', content: '今天无课无DDL', seq: 5),

        // Turn 2: broken tool_calls (missing call_4 result) -> MUST be filtered
        AiChatMessage(id: 'u2', conversationId: 'c', role: 'user', content: '残缺工具轮', seq: 6),
        AiChatMessage(
          id: 'tc2',
          conversationId: 'c',
          role: 'assistant',
          entryType: AiMessageEntryType.toolCall,
          toolCalls: const [
            AiToolCall(id: 'call_3', name: 'query_schedule', argumentsJson: '{}'),
            AiToolCall(id: 'call_4', name: 'query_tasks', argumentsJson: '{}'),
          ],
          seq: 7,
        ),
        AiChatMessage(
          id: 'tr3',
          conversationId: 'c',
          role: 'tool',
          entryType: AiMessageEntryType.toolResult,
          toolCallId: 'call_3',
          toolName: 'query_schedule',
          content: '{}',
          seq: 8,
        ),

        // Turn 3: errored turn -> MUST be filtered
        AiChatMessage(id: 'u3', conversationId: 'c', role: 'user', content: '失败的问题', seq: 9),
        AiChatMessage(
          id: 'a3',
          conversationId: 'c',
          role: 'assistant',
          content: '',
          errorMessage: '超时',
          seq: 10,
        ),

        // Turn 4: orphan tool result -> MUST be filtered
        AiChatMessage(id: 'u4', conversationId: 'c', role: 'user', content: '孤立工具轮', seq: 11),
        AiChatMessage(
          id: 'tr_orphan',
          conversationId: 'c',
          role: 'tool',
          entryType: AiMessageEntryType.toolResult,
          toolCallId: 'call_missing',
          toolName: 'query_schedule',
          content: '{}',
          seq: 12,
        ),

        // Turn 5: archived turn -> excluded by groupIntoTurns
        AiChatMessage(
          id: 'u5',
          conversationId: 'c',
          role: 'user',
          content: '已归档问题',
          seq: 13,
          isArchived: true,
        ),

        // Turn 6: active mid-loop turn with complete tool result -> MUST be kept
        AiChatMessage(id: 'u6', conversationId: 'c', role: 'user', content: '当前进行中问题', seq: 14),
        AiChatMessage(
          id: 'tc6',
          conversationId: 'c',
          role: 'assistant',
          entryType: AiMessageEntryType.toolCall,
          toolCalls: const [
            AiToolCall(id: 'call_6', name: 'query_study_data', argumentsJson: '{"dataType":"summary"}'),
          ],
          seq: 15,
        ),
        AiChatMessage(
          id: 'tr6',
          conversationId: 'c',
          role: 'tool',
          entryType: AiMessageEntryType.toolResult,
          toolCallId: 'call_6',
          toolName: 'query_study_data',
          content: '{"subjects":[]}',
          seq: 16,
        ),
      ];

      final groups = ContextWindowBuilder.groupIntoTurns(msgs);
      expect(groups.map((g) => g.userMessage.id), ['u1', 'u2', 'u3', 'u4', 'u6']);

      final sanitized = ContextWindowBuilder.sanitizeTurnsForApi(groups);
      expect(sanitized.map((g) => g.userMessage.id), ['u1', 'u6']);
    });
  });

  group('ContextUsageSnapshot & CompactionPolicy hysteresis', () {
    test('anchors token counting to lastTotalTokens at lastUsageSeq and resets after compaction', () {
      final conv = AiChatConversation(
        id: 'c1',
        title: '测试',
        lastPromptTokens: 11000,
        lastTotalTokens: 12000,
        lastUsageSeq: 4,
        contextWindowLimit: 64000,
        latestCompactionSeq: 0,
      );
      final msgs = [
        AiChatMessage(id: 'u1', conversationId: 'c1', role: 'user', content: '一二三四五', seq: 1),
        AiChatMessage(id: 'a1', conversationId: 'c1', role: 'assistant', content: '六七八九十', seq: 4),
        AiChatMessage(id: 'u2', conversationId: 'c1', role: 'user', content: '新增十个汉字测试增量', seq: 5),
      ];

      final anchoredUsage = ContextWindowBuilder.estimateUsage(
        systemPrompt: '系统提示词',
        messages: msgs,
        conversation: conv,
      );
      expect(anchoredUsage.isAnchoredToProviderUsage, isTrue);
      expect(
        anchoredUsage.currentTokens,
        12000 + TokenEstimator.estimateMessage(msgs[2]),
      );

      // Once compacted through seq 4, lastUsageSeq (4) <= latestCompactionSeq (4) -> unanchored fresh estimate
      final compaction = AiChatCompaction(
        id: 'cmp-1',
        conversationId: 'c1',
        summary: '简短摘要',
        compactedThroughSeq: 4,
      );
      final postCompactUsage = ContextWindowBuilder.estimateUsage(
        systemPrompt: '系统提示词',
        messages: msgs,
        conversation: conv.copyWith(latestCompactionSeq: 4),
        latestCompaction: compaction,
      );
      expect(postCompactUsage.isAnchoredToProviderUsage, isFalse);
      expect(
        postCompactUsage.tokensSinceLastCompaction,
        TokenEstimator.estimateMessage(msgs[2]),
      );
    });

    test('enforces double-watermark hysteresis to avoid thrashing near threshold', () {
      const policy = CompactionPolicy(
        autoCompactRatio: 0.75,
        targetPostCompactRatio: 0.55,
        keepRecentTurns: 2,
        minKeepRecentTurns: 1,
        minCompactDeltaTokens: 500,
        minNetSavingsTokens: 200,
        estimatedSummaryTokens: 100,
      );

      // Build 5 turns, each ~300 tokens
      final turns = <AiTurnGroup>[];
      var seq = 1;
      for (var i = 0; i < 5; i++) {
        final u = AiChatMessage(
          id: 'u$i',
          conversationId: 'c1',
          role: 'user',
          content: '这是第$i轮比较长的中文问题，用来测试双水位迟滞压缩策略是否能正确识别净收益与增量门槛' * 3,
          seq: seq++,
        );
        final a = AiChatMessage(
          id: 'a$i',
          conversationId: 'c1',
          role: 'assistant',
          content: '这是第$i轮比较长的中文回答内容，包含足够多的文本以跨越最小净节省阈值' * 3,
          seq: seq++,
        );
        turns.add(AiTurnGroup(userMessage: u, tailMessages: [a]));
      }

      // Case 1: below high watermark (1500 * 0.75 = 1125)
      final belowHigh = policy.planAutoCompaction(
        activeTurns: turns,
        usage: const ContextUsageSnapshot(
          currentTokens: 1100,
          contextWindowLimit: 1500,
          tokensSinceLastCompaction: 800,
          latestCompactionSeq: 0,
          isAnchoredToProviderUsage: false,
        ),
        baseSystemAndToolsTokens: 100,
      );
      expect(belowHigh.shouldCompact, isFalse);
      expect(belowHigh.skipReason, 'below_high_watermark');

      // Case 2: above high watermark, but delta since last compaction < 500 -> anti-thrashing skip!
      final lowDelta = policy.planAutoCompaction(
        activeTurns: turns,
        usage: const ContextUsageSnapshot(
          currentTokens: 1200,
          contextWindowLimit: 1500,
          tokensSinceLastCompaction: 300,
          latestCompactionSeq: 10,
          isAnchoredToProviderUsage: false,
        ),
        baseSystemAndToolsTokens: 100,
      );
      expect(lowDelta.shouldCompact, isFalse);
      expect(lowDelta.skipReason, 'below_min_compact_delta');

      // Case 3: both high watermark and delta met -> triggers and shrinks keepCount toward target
      final triggered = policy.planAutoCompaction(
        activeTurns: turns,
        usage: const ContextUsageSnapshot(
          currentTokens: 1300,
          contextWindowLimit: 1500,
          tokensSinceLastCompaction: 900,
          latestCompactionSeq: 0,
          isAnchoredToProviderUsage: false,
        ),
        baseSystemAndToolsTokens: 100,
      );
      expect(triggered.shouldCompact, isTrue);
      expect(triggered.turnsToCompact.length, greaterThanOrEqualTo(2));
      expect(triggered.turnsToKeep.length, greaterThanOrEqualTo(1));
      expect(triggered.compactedThroughSeq, triggered.turnsToCompact.last.lastSeq);
    });

    test('manual compaction keeps 2 recent turns (or 1 when total <= 2) and skips when <= 1', () {
      const policy = CompactionPolicy();
      AiTurnGroup makeTurn(int i) => AiTurnGroup(
        userMessage: AiChatMessage(
          id: 'u$i',
          conversationId: 'c',
          role: 'user',
          content: 'Q$i',
          seq: i * 2 + 1,
        ),
        tailMessages: [
          AiChatMessage(
            id: 'a$i',
            conversationId: 'c',
            role: 'assistant',
            content: 'A$i',
            seq: i * 2 + 2,
          ),
        ],
      );

      expect(policy.planManualCompaction(activeTurns: []).shouldCompact, isFalse);
      expect(policy.planManualCompaction(activeTurns: [makeTurn(0)]).shouldCompact, isFalse);

      final twoTurns = policy.planManualCompaction(
        activeTurns: [makeTurn(0), makeTurn(1)],
      );
      expect(twoTurns.shouldCompact, isTrue);
      expect(twoTurns.turnsToCompact.length, 1);
      expect(twoTurns.turnsToKeep.length, 1);
      expect(twoTurns.compactedThroughSeq, 2);

      final fiveTurns = policy.planManualCompaction(
        activeTurns: [for (var i = 0; i < 5; i++) makeTurn(i)],
      );
      expect(fiveTurns.shouldCompact, isTrue);
      expect(fiveTurns.turnsToCompact.length, 3);
      expect(fiveTurns.turnsToKeep.length, 2);
      expect(fiveTurns.compactedThroughSeq, 6);
    });
  });

  group('Compaction prompt truncation & deterministic fallback summary', () {
    test('truncates oversized tool_result (<=800), message (<=1600), and total prompt (<=24000)', () {
      final hugeTurns = [
        for (var i = 0; i < 20; i++)
          AiTurnGroup(
            userMessage: AiChatMessage(
              id: 'u$i',
              conversationId: 'c',
              role: 'user',
              content: 'U' * 3000,
              seq: i * 3 + 1,
            ),
            tailMessages: [
              AiChatMessage(
                id: 'tr$i',
                conversationId: 'c',
                role: 'tool',
                entryType: AiMessageEntryType.toolResult,
                toolCallId: 'call_$i',
                toolName: 'query_schedule',
                content: 'T' * 2000,
                seq: i * 3 + 2,
              ),
              AiChatMessage(
                id: 'a$i',
                conversationId: 'c',
                role: 'assistant',
                content: 'A' * 3000,
                seq: i * 3 + 3,
              ),
            ],
          ),
      ];

      final input = ContextWindowBuilder.buildCompactionPromptInput(
        turnsToCompact: [hugeTurns.first],
        focusHint: '保留考试时间',
      );
      expect(input, contains('保留考试时间'));
      expect(input, contains('…[已截断]'));
      // Tool result line must not contain 900+ T's
      expect(input.contains('T' * 850), isFalse);
      // Message line must not contain 1650+ U's or A's
      expect(input.contains('U' * 1650), isFalse);
      expect(input.contains('A' * 1650), isFalse);

      final fullInput = ContextWindowBuilder.buildCompactionPromptInput(
        turnsToCompact: hugeTurns,
      );
      expect(
        fullInput.length,
        lessThanOrEqualTo(ContextWindowBuilder.maxCompactionPromptInputChars),
      );
    });

    test('builds deterministic fallback summary preserving user query, tools and plan status', () {
      final turn = AiTurnGroup(
        userMessage: AiChatMessage(
          id: 'u1',
          conversationId: 'c',
          role: 'user',
          content: '帮我把下周三的高数课调到周五',
          seq: 1,
        ),
        tailMessages: [
          AiChatMessage(
            id: 'tc1',
            conversationId: 'c',
            role: 'assistant',
            entryType: AiMessageEntryType.toolCall,
            toolCalls: const [
              AiToolCall(id: 'c1', name: 'stage_workspace_plan', argumentsJson: '{}'),
            ],
            seq: 2,
          ),
          AiChatMessage(
            id: 'tr1',
            conversationId: 'c',
            role: 'tool',
            entryType: AiMessageEntryType.toolResult,
            toolCallId: 'c1',
            toolName: 'stage_workspace_plan',
            content: '{"ok":true}',
            seq: 3,
          ),
          AiChatMessage(
            id: 'a1',
            conversationId: 'c',
            role: 'assistant',
            content: '已为您生成调课预览卡。',
            commitStatus: AiChatCommitStatus.committed,
            plan: AiActionPlan(
              workflowKind: AiWorkflowKind.noticeScheduleDdl,
              summary: '高数第10周调课',
              activeSemesterId: 'sem-1',
              activeSemesterName: '默认',
              scheduleSlots: [
                StagedScheduleSlotOp(
                  id: 's1',
                  slotId: 'sl1',
                  resolutionKey: '高数',
                  subjectId: 'sub1',
                  subjectName: '高等数学',
                  day: 5,
                  startPeriod: 1,
                  duration: 2,
                  room: 'A101',
                  activeWeeks: const [10],
                ),
              ],
            ),
            seq: 4,
          ),
        ],
      );

      final summary = ContextWindowBuilder.buildDeterministicFallbackSummary(
        turnsToCompact: [turn],
        focusHint: '保留调课记录',
      );
      expect(summary, contains('保留调课记录'));
      expect(summary, contains('帮我把下周三的高数课调到周五'));
      expect(summary, contains('stage_workspace_plan'));
      expect(summary, contains('已确认写入工作台'));
    });
  });
}

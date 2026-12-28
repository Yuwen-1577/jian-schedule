import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../models/ai/ai_action_plan.dart';
import '../../models/ai/ai_chat_models.dart';
import '../../models/ai/ai_context_snapshot.dart';
import '../database_service.dart';
import '../document_extract_service.dart';
import '../server_contracts.dart';
import 'agent_tools.dart';
import 'ai_plan_builder.dart';
import 'context_window_builder.dart';
import 'token_estimator.dart';

/// 单次工具执行进度条目（供 UI 透明展示实时状态）。
@immutable
class AiToolProgressItem {
  const AiToolProgressItem({
    required this.id,
    required this.name,
    required this.label,
    required this.isCompleted,
    this.isError = false,
  });

  final String id;
  final String name;
  final String label;
  final bool isCompleted;
  final bool isError;

  AiToolProgressItem copyWith({
    String? id,
    String? name,
    String? label,
    bool? isCompleted,
    bool? isError,
  }) {
    return AiToolProgressItem(
      id: id ?? this.id,
      name: name ?? this.name,
      label: label ?? this.label,
      isCompleted: isCompleted ?? this.isCompleted,
      isError: isError ?? this.isError,
    );
  }
}

/// 单次多轮 Agent 执行的完整产出。
@immutable
class AgentRunResult {
  const AgentRunResult({
    required this.finalMessage,
    required this.appendedMessages,
    this.finalUsage,
    this.stagedPlan,
  });

  final AiChatMessage finalMessage;
  final List<AiChatMessage> appendedMessages;
  final AiTokenUsage? finalUsage;
  final AiActionPlan? stagedPlan;
}

/// 纯 Dart 轻量多轮 Agent 执行器（固定前缀 KV-Cache 窗口 + 原生工具循环 + 工具参数校验恢复）。
class AiAgentRunner {
  AiAgentRunner._();

  static const int maxToolRounds = 6;
  static const int attachmentTextBudget = 17500;
  static const _uuid = Uuid();

  /// 100% 静态不变的系统提示词前缀（绝不包含当前日期、学期名、课表、DDL 或课程统计）。
  static const String fixedSystemPrompt = '''
你是「简课表 V3」的智能学习助手与跨模块工作台编排引擎，擅长解答课程知识疑问、查询学习日程、梳理复习笔记，以及将用户的课程大纲、通知或练习需求整理为可审阅的操作清单。

## 核心工作原则
1. **按需调用工具，绝不臆测本地数据**：
   - 需要了解用户课表、作息时间、待办 DDL/考试、课程速记或错题统计时，请主动调用只读工具（`query_schedule`、`query_tasks`、`query_study_data`），可同轮并行发起多个只读查询以减少等待。
   - 若某只读工具未出现在工具列表中，说明用户已启用「隐私精简模式」，严禁编造或猜测任何本地课表、DDL 或错题数据，仅基于用户本轮显式输入的文本与附件作答。
   - 每条用户消息末尾附有不可变的 `[发送日期: YYYY-MM-DD 周X]` 锚点，纯日期常识或已有信息可直接作答，无需冗余调用工具。
2. **Preview-Before-Write（写库必审阅）**：
   - 任何需要新增或修改的课程、排课/调课、DDL/考试、Markdown 速记，必须调用 `stage_workspace_plan` 暂存为操作审阅清单；需要生成复习题库时，请调用 `generate_quizzes` 按单科隔离出题（多科请分别调用）。
   - 纯咨询、问答或展示已有数据时，直接用清晰准确的中文 Markdown 回复，**不要**调用写入工具。
   - 遇到“第X周周Y”等相对教学周表述，在 `stage_workspace_plan` 中直接填写 `relativeWeek`、`relativeWeekday` 与 `relativeTime`，由客户端结合学期开学日期换算。
3. **实时可视化组件协议（Generative UI）**：
   当用户查看待办/DDL 清单、查询今日/明天/本周/下周课表、或要求对比统计/排复习时间轴时，**优先使用 ` ```ui ` 原生交互卡片代替冗长 Markdown 表格**（先用 1 句自然中文概述，再输出合法的 ` ```ui ` JSON 代码块，卡片下方可补充 1–2 条冲突或重点建议）：
   - 待办清单（直接勾选完成，优先使用工具返回的真实任务 `id`）：`{"type":"task_list","title":"未来待办","taskIds":["id1","id2"]}`
   - 课程日程（可点进课程空间）：`{"type":"schedule_list","title":"下周课程","scope":"next_week"}`（`scope` 支持 `today` / `tomorrow` / `week` / `next_week`，也支持指定 `"week": 16`、`"day": 3`）
   - 对比/趋势图表：`{"type":"chart","chartType":"bar","title":"...","unit":"道","data":[{"label":"课程A","value":4}]}`（`chartType` 支持 `bar` / `line` / `donut`）
   - 指标卡/进度条/时间轴：`stats` / `progress` / `timeline` 块。
''';

  /// 执行从用户消息入库后的完整多轮 Agent 闭环。
  static Future<AgentRunResult?> runTurn({
    required DatabaseService db,
    required String conversationId,
    required AiChatMessage userMessage,
    required AiGateway gateway,
    required bool includeWorkspaceContext,
    AiChatConversation? conversation,
    AiChatCompaction? latestCompaction,
    AiContextSnapshot? contextSnapshot,
    List<AiAttachment> attachments = const [],
    Map<String, List<AiAttachment>> cachedAttachmentsByMessageId = const {},
    AiWorkflowKind? workflowHint,
    int quizCount = 6,
    AiCancelToken? cancelToken,
    required bool Function() isStaleOrCancelled,
    required Future<T> Function<T>(Future<T> work) raceWithCancel,
    ValueChanged<String>? onStageChanged,
    ValueChanged<List<AiToolProgressItem>>? onToolCallsChanged,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
    VoidCallback? onClearStreaming,
    ValueChanged<List<AiChatMessage>>? onLedgerMessagesChanged,
  }) async {
    if (isStaleOrCancelled()) return null;

    final tools = AgentToolRegistry.definitionsFor(
      includeWorkspaceContext: includeWorkspaceContext,
    );
    final state = AgentRunState(
      db: db,
      gateway: gateway,
      includeWorkspaceContext: includeWorkspaceContext,
      contextSnapshot: contextSnapshot,
      attachments: attachments,
      workflowHint: workflowHint,
      quizCountHint: quizCount,
      cancelToken: cancelToken,
    );

    final ledger = List<AiChatMessage>.from(
      await db.listAiMessages(conversationId),
    );
    if (!ledger.any((m) => m.id == userMessage.id)) {
      ledger.add(userMessage);
    }

    // 整理各活跃用户消息的附件文本与视觉图像，确保当前轮与同会话内重试均能正确携带。
    final attachmentMap = <String, List<AiAttachment>>{
      ...cachedAttachmentsByMessageId,
      if (attachments.isNotEmpty) userMessage.id: attachments,
    };
    final attachmentTextByMessageId = <String, String>{};
    final imagesByMessageId = <String, List<AiImagePayload>>{};
    for (final entry in attachmentMap.entries) {
      final text = formatAttachmentsPromptText(entry.value);
      if (text.isNotEmpty) {
        attachmentTextByMessageId[entry.key] = text;
      }
      final imgs = collectAttachmentImages(entry.value);
      if (imgs.isNotEmpty) {
        imagesByMessageId[entry.key] = imgs;
      }
    }
    if (workflowHint != null && workflowHint != AiWorkflowKind.general) {
      final existingExtra = attachmentTextByMessageId[userMessage.id] ?? '';
      final hintLine = '[优先工作流提示: ${workflowHint.value} (${workflowHint.label})]';
      attachmentTextByMessageId[userMessage.id] = existingExtra.isEmpty
          ? hintLine
          : '$existingExtra\n\n$hintLine';
    }

    final appendedMessages = <AiChatMessage>[];
    final progressItems = <AiToolProgressItem>[];
    final reasoningSegments = <String>[];

    for (var round = 0; round < maxToolRounds; round++) {
      if (isStaleOrCancelled()) return null;

      if (round == 0) {
        onStageChanged?.call('正在思考…');
      } else {
        onStageChanged?.call('正在综合工具结果…');
      }

      var roundReasoning = '';
      if (reasoningSegments.isNotEmpty) {
        onReasoningDelta?.call('\n\n');
      }

      final window = ContextWindowBuilder.build(
        systemPrompt: fixedSystemPrompt,
        messages: ledger,
        conversation: conversation,
        latestCompaction: latestCompaction,
        tools: tools,
        imagesByMessageId: imagesByMessageId,
        attachmentTextByMessageId: attachmentTextByMessageId,
      );

      final result = await raceWithCancel(
        _invokeTurn(
          gateway: gateway,
          messages: window.messages,
          tools: tools,
          toolChoice: tools.isNotEmpty ? 'auto' : null,
          cancelToken: cancelToken,
          onDelta: (chunk) {
            if (isStaleOrCancelled()) return;
            onDelta?.call(chunk);
          },
          onReasoningDelta: (chunk) {
            if (isStaleOrCancelled()) return;
            roundReasoning += chunk;
            onReasoningDelta?.call(chunk);
          },
        ),
      );

      if (isStaleOrCancelled() ||
          !await db.aiConversationExists(conversationId)) {
        return null;
      }

      final effectiveRoundReasoning = result.reasoningContent.trim().isNotEmpty
          ? result.reasoningContent.trim()
          : roundReasoning.trim();
      if (effectiveRoundReasoning.isNotEmpty) {
        reasoningSegments.add(effectiveRoundReasoning);
      }

      // VER-AI-03：过滤掉 name 为空的残缺工具调用，避免污染账本导致整组用户提问被下一轮丢弃
      final validToolCalls = result.toolCalls
          .where((tc) => tc.id.trim().isNotEmpty && tc.name.trim().isNotEmpty)
          .toList();

      // 若未触发任何有效工具调用，直接落库最终回复并更新会话 Token 账本（仅取本轮最终 usage）
      if (validToolCalls.isEmpty) {
        final finalMsg = await _persistFinalAssistantMessage(
          db: db,
          conversationId: conversationId,
          result: result,
          accumulatedReasoning: reasoningSegments.join('\n\n'),
          stagedPlan: state.stagedPlan,
        );
        appendedMessages.add(finalMsg);
        ledger.add(finalMsg);
        onLedgerMessagesChanged?.call(List<AiChatMessage>.from(ledger));

        return AgentRunResult(
          finalMessage: finalMsg,
          appendedMessages: appendedMessages,
          finalUsage: result.usage,
          stagedPlan: (state.stagedPlan != null && !state.stagedPlan!.isEmpty)
              ? state.stagedPlan
              : null,
        );
      }

      // 触发工具调用：先持久化 assistant(tool_call)，再逐个执行并持久化 tool_result
      final tcNow = DateTime.now().toUtc();
      final tcJsonLen = jsonEncode(
        validToolCalls.map((t) => t.toJson()).toList(),
      ).length;
      final toolCallMsg = await db.upsertAiMessage(
        AiChatMessage(
          id: _uuid.v4(),
          conversationId: conversationId,
          role: 'assistant',
          entryType: AiMessageEntryType.toolCall,
          content: result.content,
          reasoningContent: effectiveRoundReasoning,
          toolCalls: validToolCalls,
          promptTokens: result.usage?.promptTokens,
          completionTokens: result.usage?.completionTokens,
          totalTokens: result.usage?.totalTokens,
          cacheHitTokens: result.usage?.promptCacheHitTokens,
          estimatedTokens:
              TokenEstimator.estimateText(result.content) +
              (tcJsonLen * 0.3).ceil(),
          createdAt: tcNow,
          updatedAt: tcNow,
        ),
      );
      if (isStaleOrCancelled() ||
          !await db.aiConversationExists(conversationId)) {
        return null;
      }
      appendedMessages.add(toolCallMsg);
      ledger.add(toolCallMsg);
      onLedgerMessagesChanged?.call(List<AiChatMessage>.from(ledger));

      for (final tc in validToolCalls) {
        if (isStaleOrCancelled()) return null;

        final decodedArgs = tc.tryDecodeArguments();
        final runningLabel = AgentToolRegistry.progressLabel(
          tc.name,
          decodedArgs,
        );
        onStageChanged?.call(runningLabel);
        progressItems.add(
          AiToolProgressItem(
            id: tc.id,
            name: tc.name,
            label: runningLabel,
            isCompleted: false,
          ),
        );
        onToolCallsChanged?.call(List<AiToolProgressItem>.unmodifiable(progressItems));

        late final String toolOutputJson;
        var isError = false;

        if (decodedArgs == null) {
          // 严禁把截断或非法 JSON 参数静默当 `{}` 执行，必须回传结构化错误提示模型自愈
          isError = true;
          toolOutputJson = jsonEncode({
            'ok': false,
            'error': 'invalid_tool_arguments',
            'tool': tc.name,
            'message': '工具调用参数不是合法的 JSON 对象（可能被截断或格式错误），请修正参数后重试。',
          });
        } else {
          try {
            toolOutputJson = await raceWithCancel(
              AgentToolExecutor.execute(
                name: tc.name,
                arguments: decodedArgs,
                state: state,
              ),
            );
            isError = _isToolResultError(toolOutputJson);
          } on AiCancelledException {
            rethrow;
          } catch (e) {
            isError = true;
            toolOutputJson = jsonEncode({
              'ok': false,
              'error': 'tool_execution_failed',
              'tool': tc.name,
              'message': e.toString(),
            });
          }
        }

        if (isStaleOrCancelled() ||
            !await db.aiConversationExists(conversationId)) {
          return null;
        }

        final doneLabel = AgentToolRegistry.progressLabel(
          tc.name,
          decodedArgs,
          isCompleted: true,
          isError: isError,
        );
        final itemIdx = progressItems.indexWhere((p) => p.id == tc.id);
        if (itemIdx != -1) {
          progressItems[itemIdx] = progressItems[itemIdx].copyWith(
            label: doneLabel,
            isCompleted: true,
            isError: isError,
          );
          onToolCallsChanged?.call(
            List<AiToolProgressItem>.unmodifiable(progressItems),
          );
        }

        final trNow = DateTime.now().toUtc();
        final toolResultMsg = await db.upsertAiMessage(
          AiChatMessage(
            id: _uuid.v4(),
            conversationId: conversationId,
            role: 'tool',
            entryType: AiMessageEntryType.toolResult,
            toolCallId: tc.id,
            toolName: tc.name,
            content: toolOutputJson,
            estimatedTokens: TokenEstimator.estimateText(toolOutputJson),
            createdAt: trNow,
            updatedAt: trNow,
          ),
          updateConversationMeta: false,
        );
        if (isStaleOrCancelled() ||
            !await db.aiConversationExists(conversationId)) {
          return null;
        }
        appendedMessages.add(toolResultMsg);
        ledger.add(toolResultMsg);
        onLedgerMessagesChanged?.call(List<AiChatMessage>.from(ledger));
      }

      // 工具轮结束，清空仅属于工具声明阶段的临时流式正文，准备接收下一轮答复
      onClearStreaming?.call();
    }

    // 达到 maxToolRounds 上限：强制以 toolChoice: 'none' 执行一次最终收尾请求并落库
    if (isStaleOrCancelled()) return null;
    onStageChanged?.call('正在整理最终答复…');
    final finalWindow = ContextWindowBuilder.build(
      systemPrompt: fixedSystemPrompt,
      messages: ledger,
      conversation: conversation,
      latestCompaction: latestCompaction,
      tools: tools,
      imagesByMessageId: imagesByMessageId,
      attachmentTextByMessageId: attachmentTextByMessageId,
    );

    var finalRoundReasoning = '';
    if (reasoningSegments.isNotEmpty) {
      onReasoningDelta?.call('\n\n');
    }
    final finalResult = await raceWithCancel(
      _invokeTurn(
        gateway: gateway,
        messages: finalWindow.messages,
        tools: tools,
        toolChoice: tools.isNotEmpty ? 'none' : null,
        cancelToken: cancelToken,
        onDelta: (chunk) {
          if (isStaleOrCancelled()) return;
          onDelta?.call(chunk);
        },
        onReasoningDelta: (chunk) {
          if (isStaleOrCancelled()) return;
          finalRoundReasoning += chunk;
          onReasoningDelta?.call(chunk);
        },
      ),
    );

    if (isStaleOrCancelled() ||
        !await db.aiConversationExists(conversationId)) {
      return null;
    }

    final effectiveFinalReasoning =
        finalResult.reasoningContent.trim().isNotEmpty
            ? finalResult.reasoningContent.trim()
            : finalRoundReasoning.trim();
    if (effectiveFinalReasoning.isNotEmpty) {
      reasoningSegments.add(effectiveFinalReasoning);
    }

    final finalMsg = await _persistFinalAssistantMessage(
      db: db,
      conversationId: conversationId,
      result: finalResult,
      accumulatedReasoning: reasoningSegments.join('\n\n'),
      stagedPlan: state.stagedPlan,
    );
    appendedMessages.add(finalMsg);
    ledger.add(finalMsg);
    onLedgerMessagesChanged?.call(List<AiChatMessage>.from(ledger));

    return AgentRunResult(
      finalMessage: finalMsg,
      appendedMessages: appendedMessages,
      finalUsage: finalResult.usage,
      stagedPlan: (state.stagedPlan != null && !state.stagedPlan!.isEmpty)
          ? state.stagedPlan
          : null,
    );
  }

  static Future<AiChatMessage> _persistFinalAssistantMessage({
    required DatabaseService db,
    required String conversationId,
    required AiCompletionResult result,
    required String accumulatedReasoning,
    required AiActionPlan? stagedPlan,
  }) async {
    final now = DateTime.now().toUtc();
    final hasPlan = stagedPlan != null && !stagedPlan.isEmpty;
    var finalContent = result.content;
    if (finalContent.trim().isEmpty && hasPlan) {
      finalContent = AiPlanBuilder.composePlanAssistantMarkdown(stagedPlan);
    } else if (finalContent.trim().isEmpty) {
      finalContent = '已完成处理，但模型未返回文字回复，请重试。';
    }

    final msg = AiChatMessage(
      id: _uuid.v4(),
      conversationId: conversationId,
      role: 'assistant',
      mode: hasPlan ? AiChatMessageMode.plan : AiChatMessageMode.chat,
      content: finalContent,
      reasoningContent: accumulatedReasoning,
      plan: hasPlan ? stagedPlan : null,
      commitStatus:
          hasPlan ? AiChatCommitStatus.pending : AiChatCommitStatus.none,
      workflowKind: hasPlan ? stagedPlan.workflowKind : null,
      entryType: AiMessageEntryType.message,
      promptTokens: result.usage?.promptTokens,
      completionTokens: result.usage?.completionTokens,
      totalTokens: result.usage?.totalTokens,
      cacheHitTokens: result.usage?.promptCacheHitTokens,
      estimatedTokens: TokenEstimator.estimateText(finalContent),
      createdAt: now,
      updatedAt: now,
    );

    final persisted = await db.upsertAiMessage(msg);
    if (result.usage != null) {
      await db.updateAiConversationUsage(
        conversationId,
        lastPromptTokens: result.usage!.promptTokens,
        lastTotalTokens: result.usage!.totalTokens,
        lastUsageSeq: persisted.seq,
      );
    }
    return persisted;
  }

  static Future<AiCompletionResult> _invokeTurn({
    required AiGateway gateway,
    required List<AiChatTurn> messages,
    required List<AiToolDefinition> tools,
    required String? toolChoice,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  }) async {
    if (gateway is AgentAiGateway) {
      return gateway.completeAgentTurn(
        messages: messages,
        tools: tools,
        toolChoice: toolChoice,
        responseFormat: AiResponseFormat.text,
        // AI-04：提升 Agent 输出上限至 8192，避免推理模型（含思维链）在输出长工具参数时被提前截断
        maxTokens: 8192,
        temperature: 0.2,
        cancelToken: cancelToken,
        onDelta: onDelta,
        onReasoningDelta: onReasoningDelta,
      );
    }

    // 兼容仅实现 RichAiGateway / AiGateway 的单测桩或旧网关
    final systemPrompt =
        messages.isNotEmpty && messages.first.role == 'system'
            ? messages.first.content
            : fixedSystemPrompt;
    final startIdx =
        messages.isNotEmpty && messages.first.role == 'system' ? 1 : 0;
    final nonSystem = messages.sublist(startIdx);
    final lastUserIdx = nonSystem.lastIndexWhere((m) => m.role == 'user');
    final history = lastUserIdx > 0
        ? nonSystem.sublist(0, lastUserIdx)
        : const <AiChatTurn>[];
    final currentTurn = lastUserIdx >= 0
        ? nonSystem[lastUserIdx]
        : (nonSystem.isNotEmpty
              ? nonSystem.last
              : const AiChatTurn(role: 'user', content: ''));

    if (gateway is RichAiGateway) {
      return gateway.completeRich(
        systemPrompt: systemPrompt,
        userPrompt: currentTurn.content,
        history: history,
        images: currentTurn.images,
        responseFormat: AiResponseFormat.text,
        temperature: 0.4,
        cancelToken: cancelToken,
        onDelta: onDelta,
        onReasoningDelta: onReasoningDelta,
      );
    }

    final text = await gateway.complete(
      systemPrompt: systemPrompt,
      userPrompt: _flattenLegacyPromptWithHistory(history, currentTurn.content),
      imageBytes:
          currentTurn.images.isNotEmpty ? currentTurn.images.first.bytes : null,
      imageMimeType: currentTurn.images.isNotEmpty
          ? currentTurn.images.first.mimeType
          : null,
      extraImages:
          currentTurn.images.length > 1 ? currentTurn.images.sublist(1) : null,
      cancelToken: cancelToken,
      onDelta: onDelta,
    );
    return AiCompletionResult(content: text);
  }

  static bool _isToolResultError(String rawJson) {
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is Map && decoded['ok'] == false) return true;
    } catch (_) {}
    return false;
  }

  static String formatAttachmentsPromptText(List<AiAttachment> attachments) {
    if (attachments.isEmpty) return '';
    final buf = StringBuffer();
    buf.writeln('## 附件参考内容（共 ${attachments.length} 份）');
    var remainingBudget = attachmentTextBudget;
    for (final att in attachments) {
      buf.writeln('### [${att.name}]');
      if (att.extractedText.trim().isNotEmpty) {
        final slice = att.extractedText.length > remainingBudget
            ? '${att.extractedText.substring(0, remainingBudget)}\n...（已按总预算截断）'
            : att.extractedText;
        buf.writeln(slice);
        remainingBudget = (remainingBudget - slice.length).clamp(
          0,
          attachmentTextBudget,
        );
      } else if (att.imageBytes != null || att.scannedImages.isNotEmpty) {
        buf.writeln('（此附件为图像输入，请结合附带图片作答）');
      }
      buf.writeln();
    }
    return buf.toString().trim();
  }

  static List<AiImagePayload> collectAttachmentImages(
    List<AiAttachment> attachments,
  ) {
    final images = <AiImagePayload>[];
    for (final att in attachments) {
      if (att.imageBytes != null && att.imageBytes!.isNotEmpty) {
        images.add(
          AiImagePayload(
            bytes: att.imageBytes!,
            mimeType: att.mimeType,
            label: att.name,
          ),
        );
      }
      if (att.scannedImages.isNotEmpty) {
        images.addAll(att.scannedImages);
      }
    }
    return images.take(3).toList();
  }

  static String _flattenLegacyPromptWithHistory(
    List<AiChatTurn> history,
    String currentPrompt,
  ) {
    if (history.isEmpty) return currentPrompt;
    final buf = StringBuffer('## 最近对话上下文\n');
    for (final turn in history) {
      final speaker = turn.role == 'user' ? '用户' : '助手';
      buf.writeln('$speaker：${turn.content}');
    }
    buf
      ..writeln()
      ..writeln('## 当前提问')
      ..write(currentPrompt);
    return buf.toString();
  }
}

/// 异步/手动上下文摘要压缩执行器（支持模型摘要 + 确定性降级 + 取消检查）。
class AgentCompactionRunner {
  AgentCompactionRunner._();

  static const String _compactionSystemPrompt = '''
你是对话上下文压缩摘要助手。请将给定的早期对话轮次提炼为一份紧凑、信息无损的中文工作记忆摘要，供后续多轮对话继续准确衔接。
要求：
1. 保留用户的核心目标、关键约束、已明确的课程/日期/DDL 实体名称、已作出的决定及审阅清单状态（待确认/已写入/已撤销）。
2. 控制在 500 字以内，使用清晰的 Markdown 要点列表。
3. 严禁虚构原文未提及的任何数据或课程。
''';

  static Future<AiChatCompaction?> compact({
    required DatabaseService db,
    required String conversationId,
    required CompactionPlan plan,
    AiChatCompaction? previousCompaction,
    AiGateway? gateway,
    String? focusHint,
    AiCancelToken? cancelToken,
  }) async {
    if (!plan.shouldCompact || plan.compactedThroughSeq <= 0) {
      return null;
    }
    if (cancelToken?.isCancelled ?? false) {
      throw const AiCancelledException();
    }

    final promptInput = ContextWindowBuilder.buildCompactionPromptInput(
      previousCompaction: previousCompaction,
      turnsToCompact: plan.turnsToCompact,
      focusHint: focusHint,
    );

    String summaryText = '';
    if (gateway != null) {
      try {
        if (gateway is AgentAiGateway) {
          final res = await gateway.completeAgentTurn(
            messages: [
              const AiChatTurn(role: 'system', content: _compactionSystemPrompt),
              AiChatTurn(role: 'user', content: promptInput),
            ],
            tools: const [],
            responseFormat: AiResponseFormat.text,
            maxTokens: 1200,
            temperature: 0.1,
            cancelToken: cancelToken,
          );
          if (res.finishReason != 'length') {
            summaryText = res.content.trim();
          }
        } else if (gateway is RichAiGateway) {
          final res = await gateway.completeRich(
            systemPrompt: _compactionSystemPrompt,
            userPrompt: promptInput,
            responseFormat: AiResponseFormat.text,
            maxTokens: 1200,
            temperature: 0.1,
            cancelToken: cancelToken,
          );
          if (res.finishReason != 'length') {
            summaryText = res.content.trim();
          }
        } else {
          summaryText = (await gateway.complete(
            systemPrompt: _compactionSystemPrompt,
            userPrompt: promptInput,
            cancelToken: cancelToken,
          )).trim();
        }
      } on AiCancelledException {
        rethrow;
      } catch (_) {
        summaryText = '';
      }
    }

    if (cancelToken?.isCancelled ?? false) {
      throw const AiCancelledException();
    }

    if (summaryText.isEmpty) {
      summaryText = ContextWindowBuilder.buildDeterministicFallbackSummary(
        previousCompaction: previousCompaction,
        turnsToCompact: plan.turnsToCompact,
        focusHint: focusHint,
      );
    }

    final compaction = AiChatCompaction(
      conversationId: conversationId,
      summary: summaryText,
      compactedThroughSeq: plan.compactedThroughSeq,
      sourceMessageCount: plan.sourceMessageCount,
      summaryTokens: TokenEstimator.estimateText(summaryText),
    );

    return db.insertAiCompaction(compaction);
  }
}

import 'package:flutter/foundation.dart';

import '../../models/ai/ai_action_plan.dart';
import '../../models/ai/ai_chat_models.dart';
import '../server_contracts.dart';
import 'token_estimator.dart';

/// 一次用户提问及其后续工具调用、工具结果与最终助手回复构成的原子轮次组。
@immutable
class AiTurnGroup {
  AiTurnGroup({
    required this.userMessage,
    List<AiChatMessage> tailMessages = const [],
  }) : tailMessages = List<AiChatMessage>.unmodifiable(tailMessages);

  final AiChatMessage userMessage;
  final List<AiChatMessage> tailMessages;

  List<AiChatMessage> get allMessages => [userMessage, ...tailMessages];

  int get firstSeq => userMessage.seq;

  int get lastSeq =>
      tailMessages.isEmpty ? userMessage.seq : tailMessages.last.seq;

  bool get hasError => allMessages.any((m) => m.hasError);

  int get messageCount => 1 + tailMessages.length;

  int estimateTokens({
    Map<String, String> attachmentTextByMessageId = const {},
    Map<String, List<AiImagePayload>> imagesByMessageId = const {},
  }) {
    var total = TokenEstimator.estimateMessage(userMessage);
    final extraText = attachmentTextByMessageId[userMessage.id]?.trim() ?? '';
    if (extraText.isNotEmpty) {
      total += TokenEstimator.estimateText(extraText);
    }
    final imgs = imagesByMessageId[userMessage.id];
    if (imgs != null && imgs.isNotEmpty) {
      total += imgs.length * 512;
    }
    for (final msg in tailMessages) {
      total += TokenEstimator.estimateMessage(msg);
    }
    return total;
  }
}

/// 由 Append-Only SQLite 账本派生的 KV-Cache 友好请求上下文窗口。
@immutable
class DerivedContextWindow {
  DerivedContextWindow({
    required List<AiChatTurn> messages,
    required this.estimatedTokens,
    required this.activeTurnCount,
    this.usageAnchoredSeq,
    this.appliedCompaction,
  }) : messages = List<AiChatTurn>.unmodifiable(messages);

  final List<AiChatTurn> messages;
  final int estimatedTokens;
  final int activeTurnCount;
  final int? usageAnchoredSeq;
  final AiChatCompaction? appliedCompaction;
}

/// 当前活跃上下文窗口的 Token 占用快照。
@immutable
class ContextUsageSnapshot {
  const ContextUsageSnapshot({
    required this.currentTokens,
    required this.contextWindowLimit,
    required this.tokensSinceLastCompaction,
    required this.latestCompactionSeq,
    required this.isAnchoredToProviderUsage,
  });

  final int currentTokens;
  final int contextWindowLimit;
  final int tokensSinceLastCompaction;
  final int latestCompactionSeq;
  final bool isAnchoredToProviderUsage;

  double get usageRatio => contextWindowLimit <= 0
      ? 0.0
      : (currentTokens / contextWindowLimit).clamp(0.0, 2.0);
}

/// 摘要压缩决策计划（供自动溢出触发或 `/compact` 手动触发使用）。
@immutable
class CompactionPlan {
  CompactionPlan({
    required this.shouldCompact,
    this.skipReason,
    this.compactedThroughSeq = 0,
    List<AiTurnGroup> turnsToCompact = const [],
    List<AiTurnGroup> turnsToKeep = const [],
    this.sourceMessageCount = 0,
    this.estimatedCompactedTokens = 0,
    this.estimatedSavingsTokens = 0,
  }) : turnsToCompact = List<AiTurnGroup>.unmodifiable(turnsToCompact),
       turnsToKeep = List<AiTurnGroup>.unmodifiable(turnsToKeep);

  final bool shouldCompact;
  final String? skipReason;
  final int compactedThroughSeq;
  final List<AiTurnGroup> turnsToCompact;
  final List<AiTurnGroup> turnsToKeep;
  final int sourceMessageCount;
  final int estimatedCompactedTokens;
  final int estimatedSavingsTokens;
}

/// 双水位迟滞上下文压缩策略（避免阈值边缘抖动或无净收益空转）。
@immutable
class CompactionPolicy {
  const CompactionPolicy({
    this.autoCompactRatio = 0.75,
    this.targetPostCompactRatio = 0.55,
    this.keepRecentTurns = 4,
    this.minKeepRecentTurns = 2,
    this.minCompactDeltaTokens = 6000,
    this.minNetSavingsTokens = 3000,
    this.estimatedSummaryTokens = 800,
  });

  final double autoCompactRatio;
  final double targetPostCompactRatio;
  final int keepRecentTurns;
  final int minKeepRecentTurns;
  final int minCompactDeltaTokens;
  final int minNetSavingsTokens;
  final int estimatedSummaryTokens;

  /// 评估是否满足自动压缩的高水位与迟滞条件，并计算截断边界。
  CompactionPlan planAutoCompaction({
    required List<AiTurnGroup> activeTurns,
    required ContextUsageSnapshot usage,
    required int baseSystemAndToolsTokens,
    Map<String, String> attachmentTextByMessageId = const {},
    Map<String, List<AiImagePayload>> imagesByMessageId = const {},
  }) {
    final highWatermark = (usage.contextWindowLimit * autoCompactRatio).round();
    if (usage.currentTokens < highWatermark) {
      return CompactionPlan(
        shouldCompact: false,
        skipReason: 'below_high_watermark',
        turnsToKeep: activeTurns,
      );
    }
    if (usage.tokensSinceLastCompaction < minCompactDeltaTokens) {
      return CompactionPlan(
        shouldCompact: false,
        skipReason: 'below_min_compact_delta',
        turnsToKeep: activeTurns,
      );
    }
    if (activeTurns.length < 3) {
      return CompactionPlan(
        shouldCompact: false,
        skipReason: 'insufficient_turns',
        turnsToKeep: activeTurns,
      );
    }

    final targetBudget = (usage.contextWindowLimit * targetPostCompactRatio)
        .round();
    final turnCount = activeTurns.length;
    final maxKeep = turnCount - 2;
    var keepCount = keepRecentTurns < maxKeep ? keepRecentTurns : maxKeep;
    final floorKeep = minKeepRecentTurns < 1 ? 1 : minKeepRecentTurns;

    // 单遍 O(N) 预计算每轮 Token（计入附件文本与图片开销，AI-01），避免 while 循环中重复切片与 O(N²) 重算
    final turnTokens = List<int>.generate(
      turnCount,
      (i) => activeTurns[i].estimateTokens(
        attachmentTextByMessageId: attachmentTextByMessageId,
        imagesByMessageId: imagesByMessageId,
      ),
      growable: false,
    );
    var totalTurnTokens = 0;
    for (final t in turnTokens) {
      totalTurnTokens += t;
    }

    var keptTurnTokens = 0;
    for (var i = turnCount - keepCount; i < turnCount; i++) {
      keptTurnTokens += turnTokens[i];
    }

    final fixedPostCompactTokens =
        baseSystemAndToolsTokens + estimatedSummaryTokens;

    while (keepCount > floorKeep) {
      if (fixedPostCompactTokens + keptTurnTokens <= targetBudget) break;
      keptTurnTokens -= turnTokens[turnCount - keepCount];
      keepCount--;
    }

    if (keepCount > 1 &&
        fixedPostCompactTokens + keptTurnTokens > targetBudget) {
      keepCount = 1;
      keptTurnTokens = turnTokens[turnCount - 1];
    }

    final splitIndex = turnCount - keepCount;
    final turnsToCompact = activeTurns.sublist(0, splitIndex);
    final turnsToKeep = activeTurns.sublist(splitIndex);

    if (turnsToCompact.length < 2) {
      return CompactionPlan(
        shouldCompact: false,
        skipReason: 'insufficient_compactable_turns',
        turnsToKeep: activeTurns,
      );
    }

    final compactedTokens = totalTurnTokens - keptTurnTokens;
    final netSavings = compactedTokens - estimatedSummaryTokens;
    if (netSavings < minNetSavingsTokens) {
      return CompactionPlan(
        shouldCompact: false,
        skipReason: 'insufficient_net_savings',
        turnsToKeep: activeTurns,
      );
    }

    var sourceCount = 0;
    for (final t in turnsToCompact) {
      sourceCount += t.messageCount;
    }
    return CompactionPlan(
      shouldCompact: true,
      compactedThroughSeq: turnsToCompact.last.lastSeq,
      turnsToCompact: turnsToCompact,
      turnsToKeep: turnsToKeep,
      sourceMessageCount: sourceCount,
      estimatedCompactedTokens: compactedTokens,
      estimatedSavingsTokens: netSavings,
    );
  }

  /// 计算手动 `/compact` 压缩范围：保留最近 2 轮（若总轮次 `<= 2` 则保留最后 1 轮）；可压缩轮次为 0 时跳过。
  CompactionPlan planManualCompaction({
    required List<AiTurnGroup> activeTurns,
  }) {
    if (activeTurns.length <= 1) {
      return CompactionPlan(
        shouldCompact: false,
        skipReason: 'no_compactable_turns',
        turnsToKeep: activeTurns,
      );
    }

    final keepCount = activeTurns.length <= 2 ? 1 : 2;
    final splitIndex = activeTurns.length - keepCount;
    final turnsToCompact = activeTurns.sublist(0, splitIndex);
    final turnsToKeep = activeTurns.sublist(splitIndex);
    final compactedTokens = _sumTurnTokens(turnsToCompact);
    final sourceCount = turnsToCompact.fold<int>(
      0,
      (sum, t) => sum + t.messageCount,
    );

    return CompactionPlan(
      shouldCompact: true,
      compactedThroughSeq: turnsToCompact.last.lastSeq,
      turnsToCompact: turnsToCompact,
      turnsToKeep: turnsToKeep,
      sourceMessageCount: sourceCount,
      estimatedCompactedTokens: compactedTokens,
      estimatedSavingsTokens: (compactedTokens - estimatedSummaryTokens).clamp(
        0,
        compactedTokens,
      ),
    );
  }

  static int _sumTurnTokens(List<AiTurnGroup> turns) {
    return turns.fold<int>(0, (sum, t) => sum + t.estimateTokens());
  }
}

/// Append-Only 账本 → KV-Cache 友好上下文窗口构造器（不 import `agent_tools.dart`）。
class ContextWindowBuilder {
  const ContextWindowBuilder._();

  static const int maxToolResultSummaryChars = 800;
  static const int maxMessageSummaryChars = 1600;
  static const int maxCompactionPromptInputChars = 24000;
  static const int maxHistoricalAttachmentExcerptChars = 600;
  static const int maxImagesPerContextWindow = 3;
  static final RegExp _whitespaceRx = RegExp(r'\s+');

  /// 将唯一静态 `systemPrompt` 与最新压缩摘要合并为 `messages[0]`（`index >= 1` 绝不生成 `system`）。
  static String buildEffectiveSystemPrompt(
    String systemPrompt,
    AiChatCompaction? latestCompaction,
  ) {
    if (latestCompaction == null || latestCompaction.summary.trim().isEmpty) {
      return systemPrompt;
    }
    return '$systemPrompt\n\n---\n'
        '## 早期对话上下文摘要（覆盖至第 ${latestCompaction.compactedThroughSeq} 条记录）\n'
        '${latestCompaction.summary.trim()}';
  }

  /// 基于每条 `user` 消息持久化的 `createdAt.toLocal()` 生成不可变日级日期锚点（保障历史轮次字节恒定）。
  static String formatUserDateAnchor(DateTime createdAt) {
    final local = createdAt.toLocal();
    const weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    final weekLabel = weekdays[(local.weekday - 1).clamp(0, 6)];
    final yyyy = local.year.toString().padLeft(4, '0');
    final mm = local.month.toString().padLeft(2, '0');
    final dd = local.day.toString().padLeft(2, '0');
    return '[发送日期: $yyyy-$mm-$dd $weekLabel]';
  }

  /// 生成挂载在助手消息末尾的紧凑审阅清单状态附注，避免跨轮追问重复生成。
  static String formatPlanStatusAnnotation(
    AiActionPlan plan,
    AiChatCommitStatus status,
  ) {
    final count = plan.totalCount;
    final label = switch (status) {
      AiChatCommitStatus.pending => '待用户审阅确认（$count 项）',
      AiChatCommitStatus.committed => '已确认写入工作台（$count 项）',
      AiChatCommitStatus.undone => '已撤销（$count 项）',
      AiChatCommitStatus.none => '已生成草稿（$count 项）',
    };
    return '[操作清单状态: $label]';
  }

  /// 将活跃消息按 `user` 起点切分为有序 `List<AiTurnGroup>`（忽略已归档记录与遗留 `system` 消息）。
  static List<AiTurnGroup> groupIntoTurns(List<AiChatMessage> messages) {
    final sorted = List<AiChatMessage>.from(messages)
      ..sort((a, b) {
        if (a.seq > 0 && b.seq > 0 && a.seq != b.seq) {
          return a.seq.compareTo(b.seq);
        }
        return a.createdAt.compareTo(b.createdAt);
      });

    final groups = <AiTurnGroup>[];
    AiChatMessage? currentUser;
    var currentTail = <AiChatMessage>[];

    void flush() {
      final u = currentUser;
      if (u != null) {
        groups.add(
          AiTurnGroup(userMessage: u, tailMessages: currentTail),
        );
      }
      currentUser = null;
      currentTail = <AiChatMessage>[];
    }

    for (final msg in sorted) {
      if (msg.isArchived || msg.role == 'system') continue;
      if (msg.role == 'user') {
        flush();
        currentUser = msg;
      } else if (currentUser != null) {
        currentTail.add(msg);
      }
    }
    flush();
    return groups;
  }

  /// 校验单个轮次组内的 `assistant(tool_calls)` 与紧邻后续 `tool_result` 是否完整配对且无孤立结果。
  static bool isTurnGroupValidForApi(AiTurnGroup group) {
    if (group.hasError) return false;

    final tail = group.tailMessages;
    var i = 0;
    while (i < tail.length) {
      final msg = tail[i];
      final isToolResult =
          msg.role == 'tool' || msg.entryType == AiMessageEntryType.toolResult;
      if (isToolResult) {
        // 孤立 tool_result（前面没有配对的 assistant(tool_calls)）
        return false;
      }

      final isToolCallAssistant =
          msg.role == 'assistant' &&
          (msg.entryType == AiMessageEntryType.toolCall ||
              msg.toolCalls.isNotEmpty);
      if (isToolCallAssistant) {
        if (msg.toolCalls.isEmpty) return false;
        final expectedIds = <String>{};
        for (final tc in msg.toolCalls) {
          if (tc.id.trim().isEmpty || tc.name.trim().isEmpty) {
            return false;
          }
          expectedIds.add(tc.id);
        }

        final matchedIds = <String>{};
        var j = i + 1;
        while (j < tail.length) {
          final next = tail[j];
          final nextIsTool =
              next.role == 'tool' ||
              next.entryType == AiMessageEntryType.toolResult;
          if (!nextIsTool) break;
          final callId = next.toolCallId?.trim() ?? '';
          if (callId.isEmpty || !expectedIds.contains(callId)) {
            return false;
          }
          matchedIds.add(callId);
          j++;
        }

        if (matchedIds.length != expectedIds.length) {
          return false;
        }
        i = j;
        continue;
      }

      if (msg.role == 'assistant') {
        final hasPlan = msg.plan != null && !msg.plan!.isEmpty;
        if (msg.content.trim().isEmpty && !hasPlan) {
          return false;
        }
      }
      i++;
    }
    return true;
  }

  /// 发送前序列自愈：过滤含错误或工具调用配对残缺的轮次组，防止向远端发送孤立 `tool` 或悬挂 `tool_calls`。
  static List<AiTurnGroup> sanitizeTurnsForApi(List<AiTurnGroup> turns) {
    return [
      for (final turn in turns)
        if (isTurnGroupValidForApi(turn)) turn,
    ];
  }

  /// 计算当前上下文窗口 Token 占用快照（锚定至最近一次完整响应 `lastTotalTokens @ lastUsageSeq`，禁止跨工具轮累加）。
  static ContextUsageSnapshot estimateUsage({
    required String systemPrompt,
    required List<AiChatMessage> messages,
    AiChatConversation? conversation,
    AiChatCompaction? latestCompaction,
    List<AiToolDefinition> tools = const [],
    int? contextWindowLimitOverride,
  }) {
    final latestCompactionSeq =
        latestCompaction?.compactedThroughSeq ??
        conversation?.latestCompactionSeq ??
        0;
    final effectiveSystem0 = buildEffectiveSystemPrompt(
      systemPrompt,
      latestCompaction,
    );
    final activeAfterCompact = _filterActiveAfterCompaction(
      messages,
      latestCompactionSeq,
    );
    return _estimateUsageWithPrecomputed(
      effectiveSystem0: effectiveSystem0,
      activeAfterCompact: activeAfterCompact,
      latestCompactionSeq: latestCompactionSeq,
      conversation: conversation,
      tools: tools,
      contextWindowLimitOverride: contextWindowLimitOverride,
    );
  }

  static ContextUsageSnapshot _estimateUsageWithPrecomputed({
    required String effectiveSystem0,
    required List<AiChatMessage> activeAfterCompact,
    required int latestCompactionSeq,
    AiChatConversation? conversation,
    List<AiToolDefinition> tools = const [],
    int? contextWindowLimitOverride,
  }) {
    final configuredLimit =
        contextWindowLimitOverride ?? conversation?.contextWindowLimit ?? 64000;
    final limit = configuredLimit > 0 ? configuredLimit : 64000;
    final baseTokens = TokenEstimator.basePromptTokens(effectiveSystem0, tools);

    final lastTotalTokens = conversation?.lastTotalTokens ?? 0;
    final lastUsageSeq = conversation?.lastUsageSeq ?? 0;

    if (lastTotalTokens > 0 && lastUsageSeq > latestCompactionSeq) {
      var deltaAfterUsage = 0;
      for (final m in activeAfterCompact) {
        if (m.seq > lastUsageSeq) {
          deltaAfterUsage += TokenEstimator.estimateMessage(m);
        }
      }
      final currentTokens = lastTotalTokens + deltaAfterUsage;
      final sinceCompaction = currentTokens - baseTokens;
      return ContextUsageSnapshot(
        currentTokens: currentTokens,
        contextWindowLimit: limit,
        tokensSinceLastCompaction: sinceCompaction < 0 ? 0 : sinceCompaction,
        latestCompactionSeq: latestCompactionSeq,
        isAnchoredToProviderUsage: true,
      );
    }

    var activeMessageTokens = 0;
    for (final m in activeAfterCompact) {
      activeMessageTokens += TokenEstimator.estimateMessage(m);
    }
    return ContextUsageSnapshot(
      currentTokens: baseTokens + activeMessageTokens,
      contextWindowLimit: limit,
      tokensSinceLastCompaction: activeMessageTokens,
      latestCompactionSeq: latestCompactionSeq,
      isAnchoredToProviderUsage: false,
    );
  }

  /// 从 Append-Only 账本与最新压缩节点组装 KV-Cache 友好的请求消息序列。
  /// AI-01：强制执行上下文窗口硬预算截断、历史附件防重复全量回放以及全局图片数上限（<= 3 张），
  /// 彻底杜绝多图/大附件长会话在托管模式触发 400 永久锁死或超上下文窗口崩溃。
  static DerivedContextWindow build({
    required String systemPrompt,
    required List<AiChatMessage> messages,
    AiChatConversation? conversation,
    AiChatCompaction? latestCompaction,
    List<AiToolDefinition> tools = const [],
    Map<String, List<AiImagePayload>> imagesByMessageId = const {},
    Map<String, String> attachmentTextByMessageId = const {},
    int? contextWindowLimitOverride,
    int maxWindowImages = maxImagesPerContextWindow,
  }) {
    final effectiveSystem0 = buildEffectiveSystemPrompt(
      systemPrompt,
      latestCompaction,
    );
    final cutoffSeq =
        latestCompaction?.compactedThroughSeq ??
        conversation?.latestCompactionSeq ??
        0;
    final activeAfterCompact = _filterActiveAfterCompaction(
      messages,
      cutoffSeq,
    );
    final sanitizedTurns = sanitizeTurnsForApi(
      groupIntoTurns(activeAfterCompact),
    );

    final configuredLimit =
        contextWindowLimitOverride ?? conversation?.contextWindowLimit ?? 64000;
    final windowLimit = configuredLimit > 0 ? configuredLimit : 64000;
    final hardPromptBudget = (windowLimit * 0.90).round();
    final baseTokens = TokenEstimator.basePromptTokens(effectiveSystem0, tools);

    // 1. 历史轮次不再重复全量回放 17.5KB 附件全文，仅当前最新轮携带完整附件内容；
    //    全局视觉图片按“最新轮优先”倒序分配，总张数严格 <= maxWindowImages（兼容 ai-proxy MAX_IMAGES=3）。
    final effectiveAttachmentTextById = <String, String>{};
    final effectiveImagesById = <String, List<AiImagePayload>>{};
    var remainingImageSlots = maxWindowImages < 0 ? 0 : maxWindowImages;

    for (var i = sanitizedTurns.length - 1; i >= 0; i--) {
      final isLatestTurn = i == sanitizedTurns.length - 1;
      final u = sanitizedTurns[i].userMessage;
      final rawExtra = attachmentTextByMessageId[u.id]?.trim() ?? '';
      if (rawExtra.isNotEmpty) {
        if (isLatestTurn || rawExtra.length <= maxHistoricalAttachmentExcerptChars) {
          effectiveAttachmentTextById[u.id] = rawExtra;
        } else {
          effectiveAttachmentTextById[u.id] =
              '${rawExtra.substring(0, maxHistoricalAttachmentExcerptChars)}\n'
              '…（早期轮次附件已省略重复全文以节省上下文）';
        }
      }
      final imgs = imagesByMessageId[u.id];
      if (imgs != null && imgs.isNotEmpty && remainingImageSlots > 0) {
        final takeCount = imgs.length > remainingImageSlots
            ? remainingImageSlots
            : imgs.length;
        effectiveImagesById[u.id] = imgs.sublist(0, takeCount);
        remainingImageSlots -= takeCount;
      }
    }

    // 2. 强制硬上下文窗口预算裁剪：若总估算 Token 超过 90% 窗口上限，从最早轮次开始丢弃（始终至少保留最新 1 轮）。
    var boundedTurns = sanitizedTurns;
    if (sanitizedTurns.length > 1) {
      final turnCosts = List<int>.generate(
        sanitizedTurns.length,
        (i) => sanitizedTurns[i].estimateTokens(
          attachmentTextByMessageId: effectiveAttachmentTextById,
          imagesByMessageId: effectiveImagesById,
        ),
        growable: false,
      );
      var totalTokens = baseTokens;
      for (final c in turnCosts) {
        totalTokens += c;
      }
      var startIdx = 0;
      while (startIdx < sanitizedTurns.length - 1 &&
          totalTokens > hardPromptBudget) {
        totalTokens -= turnCosts[startIdx];
        startIdx++;
      }
      if (startIdx > 0) {
        boundedTurns = sanitizedTurns.sublist(startIdx);
      }
    }

    final apiMessages = <AiChatTurn>[
      AiChatTurn(role: 'system', content: effectiveSystem0),
    ];

    for (final turn in boundedTurns) {
      final u = turn.userMessage;
      final extraAttachmentText = effectiveAttachmentTextById[u.id] ?? '';
      final buffer = StringBuffer();
      if (u.content.isNotEmpty) {
        buffer.write(u.content);
      }
      if (extraAttachmentText.isNotEmpty) {
        if (buffer.isNotEmpty) buffer.write('\n\n');
        buffer.write(extraAttachmentText);
      }
      final dateAnchor = formatUserDateAnchor(u.createdAt);
      if (buffer.isNotEmpty) buffer.write('\n');
      buffer.write(dateAnchor);

      apiMessages.add(
        AiChatTurn(
          role: 'user',
          content: buffer.toString(),
          images: effectiveImagesById[u.id] ?? const [],
        ),
      );

      for (final msg in turn.tailMessages) {
        if (msg.role == 'assistant' && msg.toolCalls.isNotEmpty) {
          apiMessages.add(
            AiChatTurn(
              role: 'assistant',
              content: msg.content,
              reasoningContent: msg.reasoningContent,
              toolCalls: msg.toolCalls,
            ),
          );
        } else if (msg.role == 'tool' ||
            msg.entryType == AiMessageEntryType.toolResult) {
          apiMessages.add(
            AiChatTurn(
              role: 'tool',
              content: msg.content,
              toolCallId: msg.toolCallId,
              name: msg.toolName,
            ),
          );
        } else if (msg.role == 'assistant') {
          var content = msg.content;
          if (msg.plan != null && !msg.plan!.isEmpty) {
            final note = formatPlanStatusAnnotation(
              msg.plan!,
              msg.commitStatus,
            );
            content = content.isEmpty ? note : '$content\n$note';
          }
          apiMessages.add(AiChatTurn(role: 'assistant', content: content));
        }
      }
    }

    final usage = _estimateUsageWithPrecomputed(
      effectiveSystem0: effectiveSystem0,
      activeAfterCompact: activeAfterCompact,
      latestCompactionSeq: cutoffSeq,
      conversation: conversation,
      tools: tools,
      contextWindowLimitOverride: contextWindowLimitOverride,
    );

    return DerivedContextWindow(
      messages: apiMessages,
      estimatedTokens: usage.currentTokens,
      activeTurnCount: sanitizedTurns.length,
      usageAnchoredSeq: usage.isAnchoredToProviderUsage
          ? conversation?.lastUsageSeq
          : null,
      appliedCompaction: latestCompaction,
    );
  }

  /// 生成送入摘要模型的裁剪输入文本（`tool_result <= 800`、普通消息 `<= 1600`、总长 `<= 24000` 字符）。
  static String buildCompactionPromptInput({
    AiChatCompaction? previousCompaction,
    required List<AiTurnGroup> turnsToCompact,
    String? focusHint,
  }) {
    final buf = StringBuffer();
    if (focusHint != null && focusHint.trim().isNotEmpty) {
      buf.writeln('### 用户指定聚焦方向');
      buf.writeln(_truncateChars(focusHint.trim(), 400));
      buf.writeln();
    }
    if (previousCompaction != null &&
        previousCompaction.summary.trim().isNotEmpty) {
      buf.writeln('### 既有早期摘要（至第 ${previousCompaction.compactedThroughSeq} 条）');
      buf.writeln(_truncateChars(previousCompaction.summary.trim(), 4000));
      buf.writeln();
    }
    buf.writeln('### 待压缩历史对话轮次');

    for (var idx = 0; idx < turnsToCompact.length; idx++) {
      final turn = turnsToCompact[idx];
      final turnBuf = StringBuffer();
      turnBuf.writeln(
        '#### 第 ${idx + 1} 轮 (${formatUserDateAnchor(turn.userMessage.createdAt)})',
      );
      turnBuf.writeln(
        '- 用户: ${_truncateChars(turn.userMessage.content.trim(), maxMessageSummaryChars)}',
      );
      for (final msg in turn.tailMessages) {
        if (msg.role == 'tool' ||
            msg.entryType == AiMessageEntryType.toolResult) {
          final nameLabel = msg.toolName?.isNotEmpty == true
              ? '(${msg.toolName})'
              : '';
          turnBuf.writeln(
            '- 工具结果$nameLabel: ${_truncateChars(msg.content.trim(), maxToolResultSummaryChars)}',
          );
        } else if (msg.role == 'assistant' && msg.toolCalls.isNotEmpty) {
          final names = msg.toolCalls.map((t) => t.name).join(', ');
          turnBuf.writeln('- 助手调用工具: $names');
        } else if (msg.role == 'assistant') {
          if (msg.content.trim().isNotEmpty) {
            turnBuf.writeln(
              '- 助手: ${_truncateChars(msg.content.trim(), maxMessageSummaryChars)}',
            );
          }
          if (msg.plan != null && !msg.plan!.isEmpty) {
            turnBuf.writeln(
              '- 操作清单: ${msg.plan!.summary} ${formatPlanStatusAnnotation(msg.plan!, msg.commitStatus)}',
            );
          }
        }
      }
      turnBuf.writeln();

      final chunk = turnBuf.toString();
      if (buf.length + chunk.length > maxCompactionPromptInputChars) {
        final remaining = maxCompactionPromptInputChars - buf.length;
        if (remaining > 64) {
          buf.write(_truncateChars(chunk, remaining));
        }
        break;
      }
      buf.write(chunk);
    }

    final result = buf.toString();
    return result.length <= maxCompactionPromptInputChars
        ? result
        : _truncateChars(result, maxCompactionPromptInputChars);
  }

  /// 当摘要 LLM 请求失败或结果异常时，生成本地确定性结构化降级摘要。
  static String buildDeterministicFallbackSummary({
    AiChatCompaction? previousCompaction,
    required List<AiTurnGroup> turnsToCompact,
    String? focusHint,
  }) {
    final buf = StringBuffer();
    if (focusHint != null && focusHint.trim().isNotEmpty) {
      buf.writeln('- 关注重点：${_singleLine(focusHint, 120)}');
    }
    if (previousCompaction != null &&
        previousCompaction.summary.trim().isNotEmpty) {
      buf.writeln('- 早期阶段摘要：');
      buf.writeln(_truncateChars(previousCompaction.summary.trim(), 1200));
    }
    buf.writeln('- 阶段对话记录要点（共 ${turnsToCompact.length} 轮）：');
    for (var i = 0; i < turnsToCompact.length; i++) {
      final turn = turnsToCompact[i];
      final q = _singleLine(turn.userMessage.content, 80);
      final toolNames = <String>[];
      String? finalAnswer;
      String? planNote;
      for (final msg in turn.tailMessages) {
        if (msg.role == 'assistant' && msg.toolCalls.isNotEmpty) {
          toolNames.addAll(msg.toolCalls.map((t) => t.name));
        } else if (msg.role == 'assistant' && !msg.hasError) {
          if (msg.content.trim().isNotEmpty) {
            finalAnswer = _singleLine(msg.content, 100);
          }
          if (msg.plan != null && !msg.plan!.isEmpty) {
            planNote =
                '${_singleLine(msg.plan!.summary, 60)} ${formatPlanStatusAnnotation(msg.plan!, msg.commitStatus)}';
          }
        }
      }
      final parts = <String>['问「$q」'];
      if (toolNames.isNotEmpty) {
        parts.add('调用工具(${toolNames.toSet().join('/')})');
      }
      if (finalAnswer != null && finalAnswer.isNotEmpty) {
        parts.add('答「$finalAnswer」');
      }
      if (planNote != null) {
        parts.add('清单：$planNote');
      }
      buf.writeln('  ${i + 1}. ${parts.join('；')}');
    }
    return buf.toString().trim();
  }

  static List<AiChatMessage> _filterActiveAfterCompaction(
    List<AiChatMessage> messages,
    int cutoffSeq,
  ) {
    return [
      for (final msg in messages)
        if (!msg.isArchived && (cutoffSeq == 0 ? msg.seq >= 0 : msg.seq > cutoffSeq))
          msg,
    ];
  }

  static String _truncateChars(String text, int maxChars) {
    if (text.length <= maxChars) return text;
    if (maxChars <= 16) return text.substring(0, maxChars);
    return '${text.substring(0, maxChars - 8)}…[已截断]';
  }

  static String _singleLine(String text, int maxChars) {
    final normalized = text.replaceAll(_whitespaceRx, ' ').trim();
    if (normalized.isEmpty) return '（无文本）';
    return normalized.length <= maxChars
        ? normalized
        : '${normalized.substring(0, maxChars - 1)}…';
  }
}

import 'dart:convert';

import '../../models/ai/ai_chat_models.dart';
import '../server_contracts.dart';

/// 本地轻量 Token 估算器（不依赖任何平台原生 tokenizer，不 import `agent_tools.dart`）。
///
/// 估算规则：
/// - CJK 字符按 `1.6` tokens；
/// - 非 CJK 字符按 `0.3` tokens；
/// - 每条消息附加 `+8` 结构开销；
/// - 计入 `toolCalls` JSON 与工具 schema 序列化长度。
class TokenEstimator {
  const TokenEstimator._();

  static const double cjkTokensPerChar = 1.6;
  static const double nonCjkTokensPerChar = 0.3;
  static const int perMessageOverhead = 8;

  static bool _isCjkRune(int rune) {
    return (rune >= 0x4E00 && rune <= 0x9FFF) ||
        (rune >= 0x3400 && rune <= 0x4DBF) ||
        (rune >= 0xF900 && rune <= 0xFAFF) ||
        (rune >= 0x3000 && rune <= 0x303F) ||
        (rune >= 0xFF00 && rune <= 0xFFEF);
  }

  /// 估算纯文本的 Token 数（空串返回 0，非空串至少返回 1）。
  static int estimateText(String text) {
    if (text.isEmpty) return 0;
    var score = 0.0;
    for (final rune in text.runes) {
      score += _isCjkRune(rune) ? cjkTokensPerChar : nonCjkTokensPerChar;
    }
    final rounded = score.ceil();
    return rounded < 1 ? 1 : rounded;
  }

  /// 估算单条持久化消息在上下文中的 Token 占用。
  static int estimateMessage(AiChatMessage message) {
    var total = perMessageOverhead;
    total += estimateText(message.content);
    if (message.toolCallId != null && message.toolCallId!.isNotEmpty) {
      total += estimateText(message.toolCallId!);
    }
    if (message.toolName != null && message.toolName!.isNotEmpty) {
      total += estimateText(message.toolName!);
    }
    if (message.toolCalls.isNotEmpty) {
      total += estimateText(
        jsonEncode(message.toolCalls.map((t) => t.toJson()).toList()),
      );
    }
    if (message.plan != null && !message.plan!.isEmpty) {
      total += estimateText(message.plan!.summary) + 12;
    }
    return total;
  }

  /// 估算单条即将发送给 LLM API 的 `AiChatTurn` Token 占用。
  static int estimateTurn(AiChatTurn turn) {
    var total = perMessageOverhead;
    total += estimateText(turn.content);
    if (turn.toolCallId != null && turn.toolCallId!.isNotEmpty) {
      total += estimateText(turn.toolCallId!);
    }
    if (turn.name != null && turn.name!.isNotEmpty) {
      total += estimateText(turn.name!);
    }
    if (turn.toolCalls.isNotEmpty) {
      total += estimateText(
        jsonEncode(turn.toolCalls.map((t) => t.toJson()).toList()),
      );
    }
    if (turn.images.isNotEmpty) {
      total += turn.images.length * 512;
    }
    return total;
  }

  /// 估算工具定义列表的 Token 开销。
  static int estimateTools(List<AiToolDefinition> tools) {
    if (tools.isEmpty) return 0;
    return estimateText(jsonEncode(tools.map((t) => t.toOpenAiJson()).toList()));
  }

  /// 估算固定（或含压缩摘要的）System0 与工具定义的基础 Prompt Token 开销。
  static int basePromptTokens(
    String systemPrompt, [
    List<AiToolDefinition> tools = const [],
  ]) {
    return perMessageOverhead +
        estimateText(systemPrompt) +
        estimateTools(tools);
  }
}

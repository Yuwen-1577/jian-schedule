import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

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

  static const int _maxToolCacheEntries = 24;
  static const int _maxSystemPromptCacheEntries = 16;

  // 有界工具定义 Token 缓存（避免每次估算上下文时重复 JSON 序列化静态 Schema）。
  static final List<({List<AiToolDefinition> tools, int tokens})> _toolsCache =
      [];
  static final LinkedHashMap<String, int> _systemPromptTokensCache =
      LinkedHashMap<String, int>();

  @visibleForTesting
  static int debugToolsEncodeCount = 0;

  @visibleForTesting
  static void clearCachesForTest() {
    _toolsCache.clear();
    _systemPromptTokensCache.clear();
    debugToolsEncodeCount = 0;
  }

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

  /// 估算工具定义列表的 Token 开销（带静态/同元素列表有界缓存，避免重复 JSON 序列化）。
  static int estimateTools(List<AiToolDefinition> tools) {
    if (tools.isEmpty) return 0;
    // Fast path: 列表引用完全相同（如 AgentToolRegistry 返回的 const 列表）
    for (var i = 0; i < _toolsCache.length; i++) {
      final entry = _toolsCache[i];
      if (identical(entry.tools, tools) || _sameToolDefinitions(entry.tools, tools)) {
        return entry.tokens;
      }
    }
    debugToolsEncodeCount++;
    final tokens = estimateText(
      jsonEncode(tools.map((t) => t.toOpenAiJson()).toList()),
    );
    if (_toolsCache.length >= _maxToolCacheEntries) {
      _toolsCache.removeAt(0);
    }
    _toolsCache.add((
      tools: List<AiToolDefinition>.unmodifiable(tools),
      tokens: tokens,
    ));
    return tokens;
  }

  static bool _sameToolDefinitions(
    List<AiToolDefinition> a,
    List<AiToolDefinition> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i])) return false;
    }
    return true;
  }

  /// 估算固定（或含压缩摘要的）System0 与工具定义的基础 Prompt Token 开销。
  static int basePromptTokens(
    String systemPrompt, [
    List<AiToolDefinition> tools = const [],
  ]) {
    var sysTokens = _systemPromptTokensCache.remove(systemPrompt);
    if (sysTokens == null) {
      sysTokens = estimateText(systemPrompt);
      if (_systemPromptTokensCache.length >= _maxSystemPromptCacheEntries) {
        _systemPromptTokensCache.remove(_systemPromptTokensCache.keys.first);
      }
    }
    _systemPromptTokensCache[systemPrompt] = sysTokens;
    return perMessageOverhead + sysTokens + estimateTools(tools);
  }
}

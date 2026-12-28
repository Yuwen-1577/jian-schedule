import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../models/workspace/quiz_question.dart';
import 'ai_gateway_service.dart';
import 'server_contracts.dart';

/// Markdown 笔记 / 复习提纲 → 结构化高质量刷题题库生成器。
class AiQuizGenerator {
  AiQuizGenerator._();

  static const String _systemPrompt = '''
你是一位严谨的高校专业课命题专家。请根据用户提供的课程 Markdown 笔记或复习提纲，生成高质量的考试复习题目，并严格输出纯净 JSON。

出题规则：
1. 题目必须严格限定在指定「课程名称」的学科范围内，紧扣材料核心概念、易错点、对比关系与计算逻辑，严禁跨科目混入其他学科题目或脱离材料编造。
2. 每道题包含以下字段：
   - chapter: 章节或专题名称（字符串，如"树与图"）
   - kind: 题型，仅限 "single"（单选）、"multi"（多选）、"judge"（判断）、"flashcard"（问答闪卡）
   - stem: 清晰准确的题干或提问（字符串）
   - options: 选项映射对象。
     * single / multi 必须包含 A/B/C/D 四个选项，如 {"A":"...","B":"...","C":"...","D":"..."}
     * judge 必须为 {"T":"正确","F":"错误"}
     * flashcard 必须为空对象 {}
   - answer: 正确答案。
     * single 为单个大写字母如 "B"
     * multi 为多个大写字母拼接如 "ACD"
     * judge 为 "T" 或 "F"
     * flashcard 为精炼完整的参考答案文本
   - explanation: 简洁到位的解析（客观题必写，闪卡可为空字符串）

输出格式（严禁包含任何 markdown 代码块标记或额外说明文字，直接以 { 开头）：
{
  "questions": [
    {
      "chapter": "章节名",
      "kind": "single",
      "stem": "题干内容",
      "options": {"A": "...", "B": "...", "C": "...", "D": "..."},
      "answer": "A",
      "explanation": "解析说明"
    }
  ]
}
''';

  static Future<List<QuizQuestion>> generateFromMarkdown({
    required AiGateway gateway,
    required String subjectId,
    required String subjectName,
    required String markdownSource,
    int count = 6,
    String chapterHint = '',
    AiCancelToken? cancelToken,
    Set<QuizQuestionKind> allowedKinds = const {
      QuizQuestionKind.single,
      QuizQuestionKind.multi,
      QuizQuestionKind.judge,
      QuizQuestionKind.flashcard,
    },
  }) async {
    final cleaned = markdownSource.trim();
    if (cleaned.length < 15) {
      throw const AiGatewayException('学习材料过短（至少 15 字），请先补充笔记或提纲内容');
    }
    final clampedCount = count.clamp(1, 20);
    final kinds = allowedKinds.isEmpty
        ? const {QuizQuestionKind.single, QuizQuestionKind.flashcard}
        : allowedKinds;

    final kindNames = kinds.map((k) {
      return switch (k) {
        QuizQuestionKind.single => 'single（单选题）',
        QuizQuestionKind.multi => 'multi（多选题）',
        QuizQuestionKind.judge => 'judge（判断题）',
        QuizQuestionKind.flashcard => 'flashcard（问答闪卡）',
      };
    }).join('、');

    // 截断超长文本避免超出上下文窗口
    final truncatedMaterial = cleaned.length > 12000
        ? '${cleaned.substring(0, 12000)}\n...（材料已截断）'
        : cleaned;

    final userPrompt = '''
课程名称：$subjectName
目标题量：$clampedCount 道
允许题型：$kindNames
${chapterHint.trim().isNotEmpty ? '建议章节标签：${chapterHint.trim()}\n' : ''}
请基于以下 Markdown 笔记/复习提纲出题：
---
$truncatedMaterial
---
''';

    final firstResult = await _invokeGateway(
      gateway: gateway,
      systemPrompt: _systemPrompt,
      userPrompt: userPrompt,
      temperature: 0.2,
      cancelToken: cancelToken,
    );

    final fallbackChapter =
        chapterHint.trim().isEmpty ? 'AI 智能出题' : chapterHint.trim();

    if (firstResult.finishReason != 'length') {
      try {
        return parseGeneratedQuestions(
          rawOutput: firstResult.content,
          subjectId: subjectId,
          fallbackChapter: fallbackChapter,
          allowedKinds: kinds,
        );
      } on AiGatewayException {
        // 进入一次严格 JSON 修复重试
      }
    }

    if (cancelToken?.isCancelled ?? false) {
      throw const AiCancelledException();
    }

    final repairPrompt = '''
上次出题输出${firstResult.finishReason == 'length' ? '因达到长度上限被截断 (finish_reason=length)' : '格式异常'}。
请重新生成紧凑、严格合法的 JSON（以 { 开头、} 结尾，禁止任何 Markdown 代码块围栏），保留 $clampedCount 道以内最核心的题目并精简解析字数。

原请求：
$userPrompt

上次无效/截断输出片段：
${firstResult.content.trim().length > 2500 ? firstResult.content.trim().substring(0, 2500) : firstResult.content.trim()}
''';

    final repairedResult = await _invokeGateway(
      gateway: gateway,
      systemPrompt: _systemPrompt,
      userPrompt: repairPrompt,
      temperature: 0,
      cancelToken: cancelToken,
    );

    if (repairedResult.finishReason == 'length') {
      throw AiGatewayException(
        'AI 出题输出超出长度上限被截断，请减少目标题量或精简笔记后重试',
        technicalDetail: _buildTechnicalDetail(repairedResult),
      );
    }

    try {
      return parseGeneratedQuestions(
        rawOutput: repairedResult.content,
        subjectId: subjectId,
        fallbackChapter: fallbackChapter,
        allowedKinds: kinds,
      );
    } on AiGatewayException catch (e) {
      if (firstResult.finishReason == 'length') {
        throw AiGatewayException(
          'AI 出题输出超出长度上限被截断，请减少目标题量或精简笔记后重试',
          technicalDetail:
              e.technicalDetail ?? _buildTechnicalDetail(repairedResult),
        );
      }
      throw AiGatewayException(
        e.message,
        technicalDetail:
            e.technicalDetail ?? _buildTechnicalDetail(repairedResult),
      );
    }
  }

  static Future<AiCompletionResult> _invokeGateway({
    required AiGateway gateway,
    required String systemPrompt,
    required String userPrompt,
    required double temperature,
    AiCancelToken? cancelToken,
  }) async {
    if (gateway is RichAiGateway) {
      return gateway.completeRich(
        systemPrompt: systemPrompt,
        userPrompt: userPrompt,
        responseFormat: AiResponseFormat.jsonObject,
        maxTokens: 8192,
        temperature: temperature,
        cancelToken: cancelToken,
      );
    }
    final content = await gateway.complete(
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      cancelToken: cancelToken,
    );
    return AiCompletionResult(content: content);
  }

  static String? _buildTechnicalDetail(AiCompletionResult result) {
    final compact = result.content.replaceAll(RegExp(r'\s+'), ' ').trim();
    final clipped = compact.length > 360
        ? '${compact.substring(0, 360)}…'
        : compact;
    final reason = result.finishReason != null
        ? 'finish_reason=${result.finishReason}; '
        : '';
    final out = '$reason${clipped.isEmpty ? '' : 'raw=$clipped'}'.trim();
    return out.isEmpty ? null : out;
  }

  /// 解析并严格清洗模型输出的题目 JSON，过滤掉缺题干/缺答案/格式异常及不在 [allowedKinds] 内的脏题（AI-04）。
  static List<QuizQuestion> parseGeneratedQuestions({
    required String rawOutput,
    required String subjectId,
    String fallbackChapter = 'AI 智能出题',
    Set<QuizQuestionKind>? allowedKinds,
  }) {
    final jsonText = UnifiedAiGateway.extractJsonPayload(rawOutput);
    dynamic decoded;
    try {
      decoded = jsonDecode(jsonText);
    } on FormatException catch (e) {
      final compact = rawOutput.replaceAll(RegExp(r'\s+'), ' ').trim();
      final clipped = compact.length > 360
          ? '${compact.substring(0, 360)}…'
          : compact;
      throw AiGatewayException(
        'AI 输出的题目内容不是有效 JSON，请重试',
        technicalDetail: 'error=${e.message} | raw=$clipped',
      );
    }

    final List<dynamic> rawList;
    if (decoded is List) {
      rawList = decoded;
    } else if (decoded is Map && decoded['questions'] is List) {
      rawList = decoded['questions'] as List<dynamic>;
    } else {
      throw const AiGatewayException('AI 输出格式异常：缺少 questions 数组');
    }

    const uuid = Uuid();
    final questions = <QuizQuestion>[];

    for (final item in rawList) {
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);
      final stem = (map['stem'] ?? map['question'] ?? '').toString().trim();
      var answer = (map['answer'] ?? '').toString().trim();
      if (stem.isEmpty || answer.isEmpty) continue;

      final chapterRaw = (map['chapter'] ?? '').toString().trim();
      final chapter = chapterRaw.isEmpty ? fallbackChapter : chapterRaw;

      final options = <String, String>{};
      final rawOpts = map['options'];
      if (rawOpts is Map) {
        rawOpts.forEach((k, v) {
          final key = k.toString().trim().toUpperCase();
          final val = (v ?? '').toString().trim();
          if (key.isNotEmpty && val.isNotEmpty) {
            options[key] = val;
          }
        });
      }

      final kindRaw = (map['kind'] ?? map['type'] ?? '').toString().trim();
      var kind = kindRaw.isEmpty
          ? (options.isEmpty
                ? QuizQuestionKind.flashcard
                : QuizQuestionKind.single)
          : QuizQuestionKind.fromValue(kindRaw);

      if (kind == QuizQuestionKind.judge) {
        if (options.isEmpty) {
          options['T'] = '正确';
          options['F'] = '错误';
        }
        final upper = answer.toUpperCase();
        if (upper == 'TRUE' || upper == '对' || upper == '正确' || upper == 'T') {
          answer = 'T';
        } else if (upper == 'FALSE' ||
            upper == '错' ||
            upper == '错误' ||
            upper == 'F') {
          answer = 'F';
        } else {
          // 判断题答案无法归一化为 T/F 时直接丢弃，防止生成不可作答脏题（P1-16）
          continue;
        }
      } else if (kind == QuizQuestionKind.single ||
          kind == QuizQuestionKind.multi) {
        if (options.isEmpty) {
          // 没给选项时安全降级为闪卡，避免渲染空白选项
          kind = QuizQuestionKind.flashcard;
        } else {
          if (options.length < 2) continue;
          final letters = RegExp(r'[A-Z]')
              .allMatches(answer.toUpperCase())
              .map((m) => m.group(0)!)
              .toSet()
              .toList()
            ..sort();
          if (letters.isEmpty) continue;
          // 强校验：每个答案字母必须存在于候选 options 键集合内（P1-16）
          if (letters.any((l) => !options.containsKey(l))) continue;
          answer = letters.join();
          if (letters.length > 1) kind = QuizQuestionKind.multi;
        }
      }

      if (allowedKinds != null &&
          allowedKinds.isNotEmpty &&
          !allowedKinds.contains(kind)) {
        continue;
      }

      questions.add(
        QuizQuestion(
          id: uuid.v4(),
          subjectId: subjectId,
          chapter: chapter,
          kind: kind,
          stem: stem,
          options: kind == QuizQuestionKind.flashcard ? const {} : options,
          answer: answer,
          explanation: (map['explanation'] ?? '').toString().trim(),
        ),
      );
    }

    if (questions.isEmpty) {
      throw const AiGatewayException('未能从 AI 响应中解析出有效题目，请补充更详细的提纲后重试');
    }
    return questions;
  }
}

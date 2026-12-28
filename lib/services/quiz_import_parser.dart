import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../models/workspace/quiz_question.dart';

/// 课程题库导入解析器：同时支持 JSON（数组或 `{"questions": [...]}`）与 TSV（制表符分隔文本）。
class QuizImportParser {
  QuizImportParser._();

  static const int maxImportBytes = 2 * 1024 * 1024;
  static const int maxQuestionsPerBatch = 1000;

  /// 自动识别 JSON 或 TSV 并解析为 [QuizQuestion] 列表。
  static List<QuizQuestion> parseAuto({
    required String subjectId,
    required String rawSource,
  }) {
    final cleaned = _stripBom(rawSource).trim();
    if (cleaned.isEmpty) {
      throw const FormatException('题库内容为空，请输入或选择 JSON / TSV 文件');
    }
    if (utf8.encode(cleaned).length > maxImportBytes) {
      throw const FormatException('单次导入题库体积不能超过 2 MB');
    }
    if (cleaned.startsWith('[') || cleaned.startsWith('{')) {
      return parseJson(subjectId: subjectId, jsonSource: cleaned);
    }
    return parseTsv(subjectId: subjectId, tsvSource: cleaned);
  }

  /// 解析标准 JSON 数组或 `{"questions": [...]}`（兼容 history/java 刷题 JSON）。
  static List<QuizQuestion> parseJson({
    required String subjectId,
    required String jsonSource,
  }) {
    final cleaned = _stripBom(jsonSource).trim();
    if (cleaned.isEmpty) {
      throw const FormatException('题库 JSON 内容为空');
    }
    if (utf8.encode(cleaned).length > maxImportBytes) {
      throw const FormatException('单次导入题库体积不能超过 2 MB');
    }

    final decoded = jsonDecode(cleaned);
    final List<dynamic> rawList;
    if (decoded is List) {
      rawList = decoded;
    } else if (decoded is Map && decoded['questions'] is List) {
      rawList = decoded['questions'] as List<dynamic>;
    } else {
      throw const FormatException('题库 JSON 需为数组或包含 questions 数组的对象');
    }

    const uuid = Uuid();
    final questions = <QuizQuestion>[];
    for (final item in rawList) {
      if (questions.length >= maxQuestionsPerBatch) break;
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);
      final stem = (map['stem'] ?? map['question'] ?? '').toString().trim();
      final answer = (map['answer'] ?? '').toString().trim();
      if (stem.isEmpty || answer.isEmpty) continue;

      final rawOpts = map['options'];
      final options = <String, String>{};
      if (rawOpts is Map) {
        rawOpts.forEach((k, v) {
          final key = k.toString().trim();
          final value = (v ?? '').toString().trim();
          if (key.isNotEmpty && value.isNotEmpty) {
            options[key] = value;
          }
        });
      }

      final kindRaw = (map['kind'] ?? map['type'] ?? '').toString().trim();
      final kind = _resolveKind(kindRaw, options, answer);
      final normalized = _normalizeQuestionOptionsAndAnswer(
        kind: kind,
        options: options,
        answer: answer,
      );
      if (normalized == null) continue;
      final chapterRaw = (map['chapter'] ?? '未分章').toString().trim();

      questions.add(
        QuizQuestion(
          id: uuid.v4(),
          subjectId: subjectId,
          chapter: chapterRaw.isEmpty ? '未分章' : chapterRaw,
          kind: kind,
          stem: stem,
          options: normalized.options,
          answer: normalized.answer,
          explanation: (map['explanation'] ?? '').toString().trim(),
        ),
      );
    }

    if (questions.isEmpty) {
      throw const FormatException('未解析出任何有效题目（每题至少需包含 stem 和 answer）');
    }
    return questions;
  }

  /// 解析制表符分隔文本（TSV）：
  /// - 支持带表头行（如 `题干\t答案\tA\tB\tC\tD\t解析\t章节\t题型` 或英文 `stem/answer/A/B/C/D/explanation/chapter/kind`）；
  /// - 无表头时自动按列数适配：
  ///   - 2–4 列（问答闪卡）：`题干\t答案[\t解析[\t章节]]`
  ///   - 5+ 列（客观题）：`题干\t答案\tA\tB[\tC[\tD[\t解析[\t章节[\t题型]]]]]`
  static List<QuizQuestion> parseTsv({
    required String subjectId,
    required String tsvSource,
  }) {
    final cleaned = _stripBom(tsvSource).replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (cleaned.trim().isEmpty) {
      throw const FormatException('TSV 题库内容为空');
    }
    if (utf8.encode(cleaned).length > maxImportBytes) {
      throw const FormatException('单次导入题库体积不能超过 2 MB');
    }

    // IO-08：使用支持引号内多行字段的 RFC-TSV 解析器；仅忽略不含 Tab 的纯 `#` 注释行，不误删 `#include` 等题干
    final parsedRows = _parseTsvRecords(cleaned);
    if (parsedRows.isEmpty) {
      throw const FormatException('未在 TSV 中找到有效题目行');
    }

    final firstCols = parsedRows.first;
    final headerMap = _detectHeaderColumns(firstCols);
    final startRow = headerMap != null ? 1 : 0;

    const uuid = Uuid();
    final questions = <QuizQuestion>[];

    for (var i = startRow; i < parsedRows.length; i++) {
      if (questions.length >= maxQuestionsPerBatch) break;
      final cols = parsedRows[i];
      if (cols.length < 2) continue;

      String stem;
      String answer;
      String explanation;
      String chapter;
      String kindRaw;
      final options = <String, String>{};

      if (headerMap != null) {
        String pick(String field) {
          final idx = headerMap[field];
          if (idx == null || idx < 0 || idx >= cols.length) return '';
          return cols[idx];
        }

        stem = pick('stem');
        answer = pick('answer');
        explanation = pick('explanation');
        chapter = pick('chapter');
        kindRaw = pick('kind');
        for (final key in const ['A', 'B', 'C', 'D', 'E', 'F']) {
          final val = pick('opt_$key');
          if (val.isNotEmpty) {
            options[key] = val;
          }
        }
      } else if (cols.length <= 4) {
        // 问答闪卡格式：题干 \t 答案 [\t 解析 [\t 章节]]
        stem = cols[0];
        answer = cols[1];
        explanation = cols.length >= 3 ? cols[2] : '';
        chapter = cols.length >= 4 ? cols[3] : '';
        kindRaw = '';
      } else {
        // 客观题默认列顺序：题干 \t 答案 \t A \t B [\t C [\t D [\t 解析 [\t 章节 [\t 题型]]]]]
        stem = cols[0];
        answer = cols[1];
        if (cols[2].isNotEmpty) options['A'] = cols[2];
        if (cols[3].isNotEmpty) options['B'] = cols[3];
        if (cols.length >= 5 && cols[4].isNotEmpty) options['C'] = cols[4];
        if (cols.length >= 6 && cols[5].isNotEmpty) options['D'] = cols[5];
        explanation = cols.length >= 7 ? cols[6] : '';
        chapter = cols.length >= 8 ? cols[7] : '';
        kindRaw = cols.length >= 9 ? cols[8] : '';
      }

      if (stem.isEmpty || answer.isEmpty) continue;
      final kind = _resolveKind(kindRaw, options, answer);
      final normalized = _normalizeQuestionOptionsAndAnswer(
        kind: kind,
        options: options,
        answer: answer,
      );
      if (normalized == null) continue;

      questions.add(
        QuizQuestion(
          id: uuid.v4(),
          subjectId: subjectId,
          chapter: chapter.isEmpty ? '未分章' : chapter,
          kind: kind,
          stem: stem,
          options: normalized.options,
          answer: normalized.answer,
          explanation: explanation,
        ),
      );
    }

    if (questions.isEmpty) {
      throw const FormatException(
        '未从 TSV 解析出有效题目（请用 Tab 分隔各列，每行至少包含「题干」与「答案」）',
      );
    }
    return questions;
  }

  /// 支持引号内多行文本的 TSV 记录解析；仅跳过不含制表符的 `#` 注释行（IO-08）。
  static List<List<String>> _parseTsvRecords(String input) {
    final rows = <List<String>>[];
    var currentRow = <String>[];
    final field = StringBuffer();
    var inQuotes = false;
    var atFieldStart = true;

    void finishRow() {
      currentRow.add(field.toString().trim());
      field.clear();
      atFieldStart = true;
      final hasNonEmpty = currentRow.any((c) => c.isNotEmpty);
      final isCommentLine =
          currentRow.length == 1 && currentRow.first.startsWith('#');
      if (hasNonEmpty && !isCommentLine) {
        rows.add(currentRow);
      }
      currentRow = <String>[];
    }

    for (var i = 0; i < input.length; i++) {
      final ch = input[i];
      if (inQuotes) {
        if (ch == '"') {
          if (i + 1 < input.length && input[i + 1] == '"') {
            field.write('"');
            i++;
          } else {
            inQuotes = false;
          }
        } else {
          field.write(ch);
        }
      } else {
        if (ch == '"' && atFieldStart) {
          inQuotes = true;
          atFieldStart = false;
        } else if (ch == '\t') {
          currentRow.add(field.toString().trim());
          field.clear();
          atFieldStart = true;
        } else if (ch == '\n') {
          finishRow();
        } else {
          field.write(ch);
          if (ch != ' ') atFieldStart = false;
        }
      }
    }
    if (field.isNotEmpty || currentRow.isNotEmpty) {
      finishRow();
    }
    return rows;
  }

  static String _stripBom(String input) =>
      input.startsWith('\uFEFF') ? input.substring(1) : input;

  static Map<String, int>? _detectHeaderColumns(List<String> cols) {
    final mapping = <String, int>{};
    for (var i = 0; i < cols.length; i++) {
      final key = cols[i].toLowerCase().replaceAll(RegExp(r'\s+'), '');
      if (key == 'stem' || key == 'question' || key == '题干' || key == '问题' || key == '题目') {
        mapping['stem'] = i;
      } else if (key == 'answer' || key == 'ans' || key == '答案' || key == '参考答案') {
        mapping['answer'] = i;
      } else if (key == 'explanation' || key == 'analysis' || key == '解析' || key == '答案解析') {
        mapping['explanation'] = i;
      } else if (key == 'chapter' || key == '章节' || key == '分类') {
        mapping['chapter'] = i;
      } else if (key == 'kind' || key == 'type' || key == '题型') {
        mapping['kind'] = i;
      } else if (key == 'a' || key == 'optiona' || key == '选项a') {
        mapping['opt_A'] = i;
      } else if (key == 'b' || key == 'optionb' || key == '选项b') {
        mapping['opt_B'] = i;
      } else if (key == 'c' || key == 'optionc' || key == '选项c') {
        mapping['opt_C'] = i;
      } else if (key == 'd' || key == 'optiond' || key == '选项d') {
        mapping['opt_D'] = i;
      } else if (key == 'e' || key == 'optione' || key == '选项e') {
        mapping['opt_E'] = i;
      } else if (key == 'f' || key == 'optionf' || key == '选项f') {
        mapping['opt_F'] = i;
      }
    }
    if (mapping.containsKey('stem') && mapping.containsKey('answer')) {
      return mapping;
    }
    return null;
  }

  /// 将各种判断题答案表述归一化为 `'T'`（正确）或 `'F'`（错误）；无法识别时返回 `null`。
  static String? normalizeJudgeAnswer(String raw) {
    final cleaned = raw.trim().toUpperCase();
    switch (cleaned) {
      case 'T':
      case 'TRUE':
      case '对':
      case '正确':
      case '是':
      case '√':
      case '✓':
      case 'YES':
      case 'Y':
      case '1':
        return 'T';
      case 'F':
      case 'FALSE':
      case '错':
      case '错误':
      case '否':
      case '×':
      case '✕':
      case '✗':
      case 'NO':
      case 'N':
      case '0':
        return 'F';
      default:
        return null;
    }
  }

  /// 统一解析客观题（单选/多选/判断）在当前选项集合中对应的标准大写选项键集合。
  static Set<String> resolveObjectiveExpectedKeys(QuizQuestion question) {
    final rawAnswer = question.answer.trim();
    final optionKeysUpper = question.options.keys
        .map((k) => k.trim().toUpperCase())
        .where((k) => k.isNotEmpty)
        .toSet();

    if (question.kind == QuizQuestionKind.judge) {
      final upper = rawAnswer.toUpperCase();
      // 若题库使用了自定义选项键（如 A=正确, B=错误）且答案直接是该键
      if (optionKeysUpper.isNotEmpty && optionKeysUpper.contains(upper)) {
        return {upper};
      }
      final norm = normalizeJudgeAnswer(rawAnswer);
      if (norm != null) {
        if (optionKeysUpper.isEmpty || optionKeysUpper.contains(norm)) {
          return {norm};
        }
        // 反查选项值（例如 options: {A: 正确, B: 错误}, answer: TRUE / 对）
        for (final entry in question.options.entries) {
          if (normalizeJudgeAnswer(entry.value) == norm) {
            return {entry.key.trim().toUpperCase()};
          }
        }
        return {norm};
      }
      return upper.isEmpty ? const {} : {upper};
    }

    // 单选 / 多选：仅提取合法字母或数字选项键，不把 TRUE/FALSE 拆成字母
    final extracted = RegExp(r'[A-Z0-9]')
        .allMatches(rawAnswer.toUpperCase())
        .map((m) => m.group(0)!)
        .toSet();
    if (optionKeysUpper.isNotEmpty) {
      final matched = extracted.intersection(optionKeysUpper);
      if (matched.isNotEmpty) return matched;
    }
    return extracted;
  }

  /// IO-08：校验并规范化题型选项与答案；非法客观题（空选项/<2选项）或非法判断题答案返回 null 予以过滤。
  static ({Map<String, String> options, String answer})?
  _normalizeQuestionOptionsAndAnswer({
    required QuizQuestionKind kind,
    required Map<String, String> options,
    required String answer,
  }) {
    final nextOptions = Map<String, String>.from(options);
    var nextAnswer = answer.trim();
    if (kind == QuizQuestionKind.judge) {
      final norm = normalizeJudgeAnswer(nextAnswer);
      if (nextOptions.isEmpty) {
        if (norm == null) return null;
        nextOptions['T'] = '正确';
        nextOptions['F'] = '错误';
        nextAnswer = norm;
      } else {
        final upperKeys = nextOptions.keys
            .map((k) => k.trim().toUpperCase())
            .toSet();
        if (norm != null &&
            (upperKeys.contains('T') || upperKeys.contains('F'))) {
          nextAnswer = norm;
        } else if (upperKeys.contains(nextAnswer.toUpperCase())) {
          nextAnswer = nextAnswer.toUpperCase();
        } else if (norm != null) {
          String? matchedKey;
          for (final entry in nextOptions.entries) {
            if (normalizeJudgeAnswer(entry.value) == norm) {
              matchedKey = entry.key.trim().toUpperCase();
              break;
            }
          }
          if (matchedKey == null) return null;
          nextAnswer = matchedKey;
        } else {
          return null;
        }
      }
    } else if (kind == QuizQuestionKind.single ||
        kind == QuizQuestionKind.multi) {
      if (nextOptions.length < 2) {
        return null;
      }
      final upperKeys = nextOptions.keys
          .map((k) => k.trim().toUpperCase())
          .where((k) => k.isNotEmpty)
          .toSet();
      final extracted = RegExp(r'[A-Z0-9]')
          .allMatches(nextAnswer.toUpperCase())
          .map((m) => m.group(0)!)
          .toSet();
      if (extracted.isEmpty ||
          extracted.any((k) => !upperKeys.contains(k))) {
        return null;
      }
    }
    return (options: nextOptions, answer: nextAnswer);
  }

  static QuizQuestionKind _resolveKind(
    String kindRaw,
    Map<String, String> options,
    String answer,
  ) {
    final normalized = kindRaw.trim().toLowerCase();
    if (normalized.isNotEmpty) {
      switch (normalized) {
        case 'single':
        case '单选':
        case '单选题':
          return QuizQuestionKind.single;
        case 'multi':
        case 'multiple':
        case '多选':
        case '多选题':
          return QuizQuestionKind.multi;
        case 'judge':
        case 'boolean':
        case 'tf':
        case '判断':
        case '判断题':
          return QuizQuestionKind.judge;
        case 'flashcard':
        case 'qa':
        case '闪卡':
        case '问答':
        case '简答':
          return QuizQuestionKind.flashcard;
        default:
          return QuizQuestionKind.fromValue(normalized);
      }
    }

    if (options.isEmpty) {
      if (normalizeJudgeAnswer(answer) != null &&
          answer.trim() != '1' &&
          answer.trim() != '0') {
        return QuizQuestionKind.judge;
      }
      return QuizQuestionKind.flashcard;
    }

    if (options.length == 2) {
      final vals = options.values.map((v) => v.trim().toLowerCase()).toSet();
      final isTf = vals.every(
        (v) => const {'正确', '错误', '对', '错', 'true', 'false', '是', '否'}
            .contains(v),
      );
      if (isTf) return QuizQuestionKind.judge;
    }

    final letters = answer
        .toUpperCase()
        .replaceAll(RegExp(r'[^A-Z]'), '')
        .split('')
        .toSet();
    return letters.length > 1
        ? QuizQuestionKind.multi
        : QuizQuestionKind.single;
  }
}

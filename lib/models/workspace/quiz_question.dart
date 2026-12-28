import 'dart:convert';

import 'package:uuid/uuid.dart';

import 'sync_metadata.dart';

enum QuizQuestionKind {
  single('single'),
  multi('multi'),
  judge('judge'),
  flashcard('flashcard');

  const QuizQuestionKind(this.value);
  final String value;

  String get label => switch (this) {
    QuizQuestionKind.single => '单选',
    QuizQuestionKind.multi => '多选',
    QuizQuestionKind.judge => '判断',
    QuizQuestionKind.flashcard => '闪卡',
  };

  static QuizQuestionKind fromValue(String? value) {
    return switch (value) {
      'multi' || 'multiple' => QuizQuestionKind.multi,
      'judge' || 'boolean' => QuizQuestionKind.judge,
      'flashcard' || 'short_answer' => QuizQuestionKind.flashcard,
      _ => QuizQuestionKind.single,
    };
  }
}

/// 课程题库题目（覆盖单选/多选/判断客观题 + 问答/背诵闪卡）。
class QuizQuestion {
  QuizQuestion({
    String? id,
    required this.subjectId,
    this.chapter = '未分章',
    this.kind = QuizQuestionKind.single,
    required this.stem,
    Map<String, String> options = const {},
    required this.answer,
    this.explanation = '',
    SyncMetadata? sync,
  }) : id = (id == null || id.isEmpty) ? const Uuid().v4() : id,
       options = Map<String, String>.unmodifiable(options),
       sync = sync ?? SyncMetadata.now();

  final String id;
  final String subjectId;
  final String chapter;
  final QuizQuestionKind kind;
  final String stem;
  final Map<String, String> options; // 如 {"A": "...", "B": "..."}；闪卡为空 Map
  final String answer; // 客观题如 "A" / "ACD" / "T"，闪卡为参考答案
  final String explanation;
  final SyncMetadata sync;

  bool get isFlashcard => kind == QuizQuestionKind.flashcard;
  bool get isMultiple => kind == QuizQuestionKind.multi;

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'subject_id': subjectId,
      'chapter': chapter,
      'kind': kind.value,
      'stem': stem,
      'options': jsonEncode(options),
      'answer': answer,
      'explanation': explanation,
      ...sync.toColumns(),
    };
  }

  factory QuizQuestion.fromMap(Map<String, dynamic> map) {
    return QuizQuestion(
      id: map['id'] as String?,
      subjectId: map['subject_id'] as String? ?? '',
      chapter: map['chapter'] as String? ?? '未分章',
      kind: QuizQuestionKind.fromValue(map['kind'] as String?),
      stem: map['stem'] as String? ?? '',
      options: _parseOptions(map['options']),
      answer: map['answer'] as String? ?? '',
      explanation: map['explanation'] as String? ?? '',
      sync: SyncMetadata.fromMap(map),
    );
  }

  QuizQuestion copyWith({
    String? id,
    String? subjectId,
    String? chapter,
    QuizQuestionKind? kind,
    String? stem,
    Map<String, String>? options,
    String? answer,
    String? explanation,
    SyncMetadata? sync,
  }) {
    return QuizQuestion(
      id: id ?? this.id,
      subjectId: subjectId ?? this.subjectId,
      chapter: chapter ?? this.chapter,
      kind: kind ?? this.kind,
      stem: stem ?? this.stem,
      options: options ?? this.options,
      answer: answer ?? this.answer,
      explanation: explanation ?? this.explanation,
      sync: sync ?? this.sync,
    );
  }

  static Map<String, String> _parseOptions(dynamic raw) {
    if (raw == null) return const {};
    try {
      final decoded = raw is String ? jsonDecode(raw) : raw;
      if (decoded is Map) {
        return decoded.map(
          (key, value) => MapEntry(key.toString(), value?.toString() ?? ''),
        );
      }
    } catch (_) {}
    return const {};
  }
}

/// 题目熟练度分级（100% 基于既有 SQLite Schema v7 字段纯计算派生，不改变云同步表结构）。
enum QuizMasteryTier {
  wrong('待攻克'),
  due('待复习'),
  learning('巩固中'),
  mastered('已掌握');

  const QuizMasteryTier(this.label);
  final String label;
}

/// 题目的作答与错题状态记录（独立成表，便于双端按最新复习时间同步错题本）。
class QuizAttempt {
  QuizAttempt({
    String? id,
    required this.questionId,
    this.isWrong = false,
    this.wrongCount = 0,
    this.correctCount = 0,
    DateTime? lastReviewedAt,
    SyncMetadata? sync,
  }) : id = (id == null || id.isEmpty) ? const Uuid().v4() : id,
       lastReviewedAt = (lastReviewedAt ?? DateTime.now()).toUtc(),
       sync = sync ?? SyncMetadata.now();

  static const List<int> _spacedIntervalDays = [1, 3, 7, 14, 30];

  final String id;
  final String questionId;
  final bool isWrong;
  final int wrongCount;
  final int correctCount;
  final DateTime lastReviewedAt;
  final SyncMetadata sync;

  int get totalAttempts => wrongCount + correctCount;

  /// 净掌握阶梯（答对升阶、曾错降阶，限制在 0..4 对应 1/3/7/14/30 天间隔）。
  int get masteryStep => (correctCount - wrongCount - 1).clamp(0, 4);

  /// 下次间隔重复复习间隔（若最近一次答错则立即到期）。
  Duration get reviewInterval {
    if (isWrong || correctCount <= 0) return Duration.zero;
    return Duration(days: _spacedIntervalDays[masteryStep]);
  }

  DateTime get nextReviewAt => lastReviewedAt.add(reviewInterval);

  bool isDueForReview([DateTime? clock]) {
    if (isWrong || correctCount <= 0) return true;
    final now = (clock ?? DateTime.now()).toUtc();
    return !now.isBefore(nextReviewAt);
  }

  QuizMasteryTier masteryTier([DateTime? clock]) {
    if (isWrong) return QuizMasteryTier.wrong;
    if (isDueForReview(clock)) return QuizMasteryTier.due;
    if (correctCount >= 3 && correctCount > wrongCount) {
      return QuizMasteryTier.mastered;
    }
    return QuizMasteryTier.learning;
  }

  /// 智能复习排序优先级分值（分值越高越优先出题：当前错题 > 到期复习 > 曾错高频 > 巩固中 > 已掌握）。
  /// 未作答新题由调用方赋予中间基准分（如 450），保证错题与到期题优先于新题，新题优先于已掌握旧题。
  int reviewPriorityScore([DateTime? clock]) {
    final now = (clock ?? DateTime.now()).toUtc();
    if (isWrong) {
      return 1000 + (wrongCount.clamp(0, 20) * 15);
    }
    if (isDueForReview(now)) {
      final overdueHours = now.difference(nextReviewAt).inHours.clamp(0, 240);
      return 650 + overdueHours + (wrongCount.clamp(0, 10) * 10);
    }
    final tier = masteryTier(now);
    if (tier == QuizMasteryTier.learning) {
      return 260 + (wrongCount.clamp(0, 10) * 12) - (correctCount.clamp(0, 10) * 8);
    }
    return (100 - (correctCount.clamp(0, 10) * 6)).clamp(10, 100);
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'question_id': questionId,
      'is_wrong': isWrong ? 1 : 0,
      'wrong_count': wrongCount,
      'correct_count': correctCount,
      'last_reviewed_at': lastReviewedAt.toUtc().toIso8601String(),
      ...sync.toColumns(),
    };
  }

  factory QuizAttempt.fromMap(Map<String, dynamic> map) {
    return QuizAttempt(
      id: map['id'] as String?,
      questionId: map['question_id'] as String? ?? '',
      isWrong: (map['is_wrong'] as int? ?? 0) != 0,
      wrongCount: map['wrong_count'] as int? ?? 0,
      correctCount: map['correct_count'] as int? ?? 0,
      lastReviewedAt:
          DateTime.tryParse(map['last_reviewed_at'] as String? ?? '')?.toUtc(),
      sync: SyncMetadata.fromMap(map),
    );
  }

  QuizAttempt recordResult({required bool correct, DateTime? clock}) {
    final now = (clock ?? DateTime.now()).toUtc();
    return QuizAttempt(
      id: id,
      questionId: questionId,
      isWrong: !correct,
      wrongCount: correct ? wrongCount : wrongCount + 1,
      correctCount: correct ? correctCount + 1 : correctCount,
      lastReviewedAt: now,
      sync: sync.markDirty(clock: clock),
    );
  }
}

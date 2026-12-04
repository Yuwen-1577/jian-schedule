import 'dart:math';

import 'package:uuid/uuid.dart';

import '../models/course.dart';
import '../models/workspace/workspace_models.dart';
import '../models/ai/ai_action_plan.dart';
import '../utils/constants.dart';

/// 模糊科目匹配器、重复 DDL 检测、排课冲突检测与全实体 AI 输出校验器。
class AiTargetResolver {
  AiTargetResolver._();

  static const _uuid = Uuid();

  /// 高校高频课程简称/别名映射表（仅在当前学期科目列表中存在目标时触发匹配）。
  static const Map<String, List<String>> _abbreviationAliases = {
    '高数': ['高等数学'],
    '线代': ['线性代数'],
    '概统': ['概率论与数理统计', '概率统计', '概率论'],
    '概率论': ['概率论与数理统计', '概率统计'],
    '计网': ['计算机网络'],
    '操统': ['操作系统', '操作系统原理'],
    'os': ['操作系统', '操作系统原理'],
    '数构': ['数据结构', '数据结构与算法'],
    'dsa': ['数据结构', '数据结构与算法'],
    '数库': ['数据库', '数据库系统概论', '数据库原理'],
    'db': ['数据库', '数据库系统概论', '数据库原理'],
    '近代史': ['中国近现代史纲要'],
    '史纲': ['中国近现代史纲要'],
    '纲要': ['中国近现代史纲要'],
    '马原': ['马克思主义基本原理'],
    '毛概': ['毛泽东思想和中国特色社会主义理论体系概论'],
    '习概': ['习近平新时代中国特色社会主义思想概论'],
    '大物': ['大学物理'],
    '大英': ['大学英语'],
    '软工': ['软件工程', '软件工程实践'],
    '计组': ['计算机组成原理'],
    '编译': ['编译原理'],
    'ai': ['人工智能', '人工智能导论'],
    'ml': ['机器学习'],
    '离散': ['离散数学'],
  };

  /// 标准化课程名：去除空格、全半角括号里的罗马数字/等级后缀（如 `(A)`、`（二）`）和尾部“课/课程”。
  static String normalizeName(String raw) {
    var s = raw.trim().toLowerCase();
    s = s.replaceAll(RegExp(r'[\s\-_·•]+'), '');
    s = s.replaceAll(
      RegExp(r'[\(（][a-z0-9一二三四五六七八九十ⅠⅡⅢⅣ上中下]+[\)）]'),
      '',
    );
    s = s.replaceAll(RegExp(r'(课程|课)$'), '');
    return s;
  }

  /// 计算单个拟议课程名对已有科目的匹配相似度（0.0 ~ 1.0）。
  static double computeSubjectSimilarity(String proposed, String existing) {
    final pRaw = proposed.trim().toLowerCase();
    final eRaw = existing.trim().toLowerCase();
    if (pRaw.isEmpty || eRaw.isEmpty) return 0.0;
    if (pRaw == eRaw) return 1.0;

    final pNorm = normalizeName(proposed);
    final eNorm = normalizeName(existing);
    if (pNorm.isEmpty || eNorm.isEmpty) return 0.0;
    if (pNorm == eNorm) return 0.96;

    // 简称别名命中
    final aliases = _abbreviationAliases[pNorm];
    if (aliases != null) {
      for (final full in aliases) {
        final fullNorm = normalizeName(full);
        if (eNorm == fullNorm) return 0.92;
        if (eNorm.contains(fullNorm) || fullNorm.contains(eNorm)) return 0.86;
      }
    }
    // 反向简称（已有科目是简称，输入是全称）
    final revAliases = _abbreviationAliases[eNorm];
    if (revAliases != null) {
      for (final full in revAliases) {
        final fullNorm = normalizeName(full);
        if (pNorm == fullNorm || pNorm.contains(fullNorm)) return 0.86;
      }
    }

    // 包含关系（如“数据结构” vs “数据结构与算法”）
    if (eNorm.contains(pNorm) || pNorm.contains(eNorm)) {
      final shorter = min(pNorm.length, eNorm.length);
      final longer = max(pNorm.length, eNorm.length);
      if (shorter >= 2) {
        final ratio = shorter / longer;
        return (0.62 + 0.30 * ratio).clamp(0.0, 0.91);
      }
    }

    // 编辑距离相似度
    final dist = _levenshtein(pNorm, eNorm);
    final maxLen = max(pNorm.length, eNorm.length);
    if (maxLen == 0) return 0.0;
    final levScore = 1.0 - (dist / maxLen);

    // 公共字符覆盖率（处理顺序微调或略写）
    final pSet = pNorm.runes.toSet();
    final eSet = eNorm.runes.toSet();
    final overlap = pSet.intersection(eSet).length;
    final jaccard = overlap / max(1, pSet.union(eSet).length);

    return max(levScore, jaccard * 0.88);
  }

  /// 为单个课程名在当前学期 `existingSubjects` 中生成置信度与消歧建议。
  static AiSubjectResolution resolveSubject({
    required String key,
    required String proposedName,
    String proposedTeacher = '',
    String proposedNote = '',
    required List<Subject> existingSubjects,
    required int fallbackColorValue,
  }) {
    final scored = <AiSubjectCandidate>[];
    for (final subj in existingSubjects) {
      var score = computeSubjectSimilarity(proposedName, subj.name);
      if (proposedTeacher.trim().isNotEmpty &&
          subj.teacher.trim().isNotEmpty &&
          (subj.teacher.contains(proposedTeacher.trim()) ||
              proposedTeacher.trim().contains(subj.teacher))) {
        score = min(1.0, score + 0.08);
      }
      if (score >= 0.40) {
        scored.add(
          AiSubjectCandidate(
            subjectId: subj.id,
            name: subj.name,
            teacher: subj.teacher,
            colorValue: subj.colorValue,
            score: score,
          ),
        );
      }
    }
    scored.sort((a, b) => b.score.compareTo(a.score));
    final topCandidates = scored.take(4).toList();

    if (topCandidates.isEmpty) {
      return AiSubjectResolution(
        key: key,
        proposedName: proposedName.trim(),
        proposedTeacher: proposedTeacher.trim(),
        proposedColorValue: fallbackColorValue,
        proposedNote: proposedNote.trim(),
        assignedSubjectId: _uuid.v4(),
        confidence: 0.0,
        candidates: const [],
        isAmbiguous: false,
        createNew: true,
      );
    }

    final best = topCandidates.first;
    final second = topCandidates.length > 1 ? topCandidates[1] : null;
    final closeTie = second != null && (best.score - second.score) < 0.12;

    if (best.score >= 0.82 && !closeTie) {
      return AiSubjectResolution(
        key: key,
        proposedName: proposedName.trim(),
        proposedTeacher: proposedTeacher.trim(),
        proposedColorValue: best.colorValue,
        proposedNote: proposedNote.trim(),
        assignedSubjectId: best.subjectId,
        matchedSubjectId: best.subjectId,
        matchedSubjectName: best.name,
        confidence: best.score,
        candidates: topCandidates,
        isAmbiguous: false,
        createNew: false,
      );
    }

    if (best.score >= 0.45) {
      // 中等置信度或并列候选：标为需消歧，默认预选最高分候选但要求用户确认
      return AiSubjectResolution(
        key: key,
        proposedName: proposedName.trim(),
        proposedTeacher: proposedTeacher.trim(),
        proposedColorValue: best.colorValue,
        proposedNote: proposedNote.trim(),
        assignedSubjectId: best.subjectId,
        matchedSubjectId: best.subjectId,
        matchedSubjectName: best.name,
        confidence: best.score,
        candidates: topCandidates,
        isAmbiguous: true,
        createNew: false,
        userConfirmed: false,
      );
    }

    return AiSubjectResolution(
      key: key,
      proposedName: proposedName.trim(),
      proposedTeacher: proposedTeacher.trim(),
      proposedColorValue: fallbackColorValue,
      proposedNote: proposedNote.trim(),
      assignedSubjectId: _uuid.v4(),
      confidence: best.score,
      candidates: topCandidates,
      isAmbiguous: false,
      createNew: true,
    );
  }

  /// 对整份 `AiActionPlan` 执行全实体校验、DDL 重复检测与排课节次/周次冲突检测。
  /// 损坏或越界条目只会被单独标黄并取消默认勾选（`需修正`），绝不连累整批合法条目。
  static void validateAndAnnotatePlan({
    required AiActionPlan plan,
    required List<Course> existingCourses,
    required List<TaskEvent> existingTasks,
    required int maxPeriod,
  }) {
    // 1. 校验科目
    for (final s in plan.subjects) {
      if (s.name.trim().isEmpty) {
        s.validationWarning = '课程名称不能为空';
        s.selected = false;
      } else if (s.name.trim().length > 80) {
        s.validationWarning = '课程名称过长（超过 80 字）';
        s.selected = false;
      }
    }

    // 2. 校验排课槽位 + 冲突检测
    for (final slot in plan.scheduleSlots) {
      final errors = <String>[];
      if (slot.day < 1 || slot.day > 7) {
        errors.add('星期需在 1–7 之间');
      }
      if (slot.startPeriod < 1 || slot.startPeriod > maxPeriod) {
        errors.add('开始节次越界（最大第 $maxPeriod 节）');
      }
      if (slot.duration < 1 || slot.startPeriod + slot.duration - 1 > maxPeriod) {
        errors.add('持续节次超出当前作息表（最大 $maxPeriod 节）');
      }
      final validWeeks = slot.activeWeeks
          .where((w) => w >= 1 && w <= maxWeekCount)
          .toSet()
          .toList()
        ..sort();
      if (validWeeks.isEmpty) {
        errors.add('缺少有效上课周次（1–$maxWeekCount）');
      } else {
        slot.activeWeeks = validWeeks;
      }

      if (errors.isNotEmpty) {
        slot.validationWarning = errors.join('；');
        slot.selected = false;
        continue;
      }

      // 与现有排课检查时间冲突（跳过调课拆分时的原槽位）
      if (plan.targetSemesterMode == AiTargetSemesterMode.activeSemester) {
        final conflictNames = <String>{};
        for (final existing in existingCourses) {
          if (existing.id == slot.splitOriginalSlotId) continue;
          if (existing.day != slot.day) continue;
          final periodOverlap =
              slot.startPeriod <= existing.endPeriod &&
              slot.endPeriod >= existing.startPeriod;
          if (!periodOverlap) continue;
          final overlapWeeks = slot.activeWeeks
              .where((w) => existing.activeWeeks.contains(w))
              .toList();
          if (overlapWeeks.isNotEmpty) {
            conflictNames.add(
              '「${existing.name}」(第${overlapWeeks.take(3).join(',')}周)',
            );
          }
        }
        if (conflictNames.isNotEmpty) {
          slot.conflictWarning = '与现有排课冲突：${conflictNames.join('、')}';
        }
      }
    }

    // 3. 校验 DDL / 考试 + ±24h 重复检测
    for (final item in plan.taskEvents) {
      final t = item.event;
      if (t.title.trim().isEmpty) {
        item.validationWarning = '任务标题不能为空';
        item.selected = false;
        continue;
      }
      if (t.dueAt.year < 2000 || t.dueAt.year > 2100) {
        item.validationWarning = '截止时间年份异常';
        item.selected = false;
        continue;
      }

      for (final existing in existingTasks) {
        if (existing.sync.isDeleted) continue;
        final hoursDiff = t.dueAt.difference(existing.dueAt).inHours.abs();
        if (hoursDiff > 24) continue;
        final sim = computeSubjectSimilarity(t.title, existing.title);
        if (sim >= 0.72) {
          item.isPossibleDuplicate = true;
          item.duplicateReason = '与现有「${existing.title}」高度相似且时间相近（±24h）';
          item.selected = false;
          break;
        }
      }
    }

    // 4. 校验 Markdown 速记
    for (final item in plan.courseNotes) {
      if (item.note.title.trim().isEmpty) {
        item.validationWarning = '速记标题不能为空';
        item.selected = false;
      } else if (item.note.markdown.trim().isEmpty) {
        item.validationWarning = '速记正文为空';
        item.selected = false;
      }
    }

    // 5. 校验题目
    for (final item in plan.quizQuestions) {
      final q = item.question;
      if (q.stem.trim().isEmpty || q.answer.trim().isEmpty) {
        item.validationWarning = '题干或参考答案缺失';
        item.selected = false;
      } else if ((q.kind == QuizQuestionKind.single ||
              q.kind == QuizQuestionKind.multi) &&
          q.options.length < 2) {
        item.validationWarning = '客观题缺少有效选项';
        item.selected = false;
      }
    }
  }

  /// 为新科目挑选与当前学期已有科目尽量不重复的预设颜色。
  static int pickNextColor(List<Subject> existing, int offset) {
    final used = existing.map((s) => s.colorValue).toSet();
    final unused = presetColors.where((c) => !used.contains(c)).toList();
    if (unused.isNotEmpty) {
      return unused[offset % unused.length];
    }
    return presetColors[offset % presetColors.length];
  }

  static int _levenshtein(String a, String b) {
    final m = a.length;
    final n = b.length;
    if (m == 0) return n;
    if (n == 0) return m;
    var prev = List<int>.generate(n + 1, (j) => j);
    var curr = List<int>.filled(n + 1, 0);
    for (var i = 1; i <= m; i++) {
      curr[0] = i;
      for (var j = 1; j <= n; j++) {
        final cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        curr[j] = min(
          min(curr[j - 1] + 1, prev[j] + 1),
          prev[j - 1] + cost,
        );
      }
      final tmp = prev;
      prev = curr;
      curr = tmp;
    }
    return prev[n];
  }
}

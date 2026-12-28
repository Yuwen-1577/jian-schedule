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

  // AI-02：同时识别括号后缀（如 (一)/(2)/(A)）与无括号尾部编号/期次（如 高等数学1/2、大学物理实验1/2、实验报告1/2、Lab 1/2、大学物理II）
  static final RegExp _identitySuffixRx = RegExp(
    r'(?:[\(（]\s*([a-z0-9一二三四五六七八九十ⅠⅡⅢⅣ上中下]+)\s*[\)）]|(?<=[\u4e00-\u9fa5\s\-_])(\d{1,2}|[ⅠⅡⅢⅣ]+|[上下]))\s*$',
    caseSensitive: false,
  );
  static final RegExp _trailingCourseWordRx = RegExp(r'(课程|课)$');
  static final RegExp _nameNoiseCharsRx = RegExp(r'[\s\-_·•]+');
  static final RegExp _compactSuffixRx = RegExp(
    r'(?:[\(（][a-z0-9一二三四五六七八九十ⅠⅡⅢⅣ上中下]+[\)）]|(?<=[\u4e00-\u9fa5])(\d{1,2}|[ⅠⅡⅢⅣ]+|[上下]))$',
    caseSensitive: false,
  );
  static final RegExp _teacherTitleNoiseRx = RegExp(
    r'(教授|副教授|讲师|老师|博士|先生|女士|\s+)',
  );
  static final RegExp _answerLetterRx = RegExp(r'[A-Z]');

  static const Map<String, String> _suffixCanonicalMap = {
    '一': '1',
    'Ⅰ': '1',
    'i': '1',
    '二': '2',
    'Ⅱ': '2',
    'ii': '2',
    '三': '3',
    'Ⅲ': '3',
    'iii': '3',
    '四': '4',
    'Ⅳ': '4',
    'iv': '4',
    '五': '5',
    '六': '6',
    '七': '7',
    '八': '8',
    '九': '9',
    '十': '10',
  };

  /// 提取课程名或任务名尾部的身份区分后缀（如 `(一)`、`1`、`2`、`(A)`、`（上）`、`II`），统一归一化为可比 token。
  static String? extractIdentitySuffix(String raw) {
    final trimmed = raw.trim().replaceAll(_trailingCourseWordRx, '').trim();
    final match = _identitySuffixRx.firstMatch(trimmed);
    if (match == null) return null;
    final token = (match.group(1) ?? match.group(2) ?? '').trim().toLowerCase();
    if (token.isEmpty) return null;
    return _suffixCanonicalMap[token] ?? token;
  }

  static String _normalizeBaseName(String raw) {
    var s = raw.trim().toLowerCase();
    // 先剥离带分隔符的后缀（如 "Lab 1" -> "Lab"），再去噪
    s = s.replaceAll(_trailingCourseWordRx, '').trim();
    s = s.replaceAll(_identitySuffixRx, '').trim();
    s = s.replaceAll(_nameNoiseCharsRx, '');
    s = s.replaceAll(_trailingCourseWordRx, '');
    s = s.replaceAll(_compactSuffixRx, '');
    s = s.replaceAll(_trailingCourseWordRx, '');
    return s;
  }

  /// 标准化课程名：去除空格与尾部“课/课程”，但**保留**身份区分后缀（如 `(一)` vs `(二)`、`(A)` vs `(B)`），
  /// 避免不同分级/分期课程被错误折叠为同一键（修复 P1-16）。
  static String normalizeName(String raw) {
    final base = _normalizeBaseName(raw);
    final suffix = extractIdentitySuffix(raw);
    if (base.isEmpty) return '';
    return suffix == null ? base : '$base($suffix)';
  }

  /// 计算单个拟议课程名对已有科目的匹配相似度（0.0 ~ 1.0）。
  static double computeSubjectSimilarity(String proposed, String existing) {
    final pRaw = proposed.trim().toLowerCase();
    final eRaw = existing.trim().toLowerCase();
    if (pRaw.isEmpty || eRaw.isEmpty) return 0.0;
    if (pRaw == eRaw) return 1.0;

    final pBase = _normalizeBaseName(proposed);
    final eBase = _normalizeBaseName(existing);
    if (pBase.isEmpty || eBase.isEmpty) return 0.0;

    final pSuffix = extractIdentitySuffix(proposed);
    final eSuffix = extractIdentitySuffix(existing);
    final pNorm = pSuffix == null ? pBase : '$pBase($pSuffix)';
    final eNorm = eSuffix == null ? eBase : '$eBase($eSuffix)';
    if (pNorm == eNorm) return 0.98;

    final hasSuffixConflict =
        pSuffix != null && eSuffix != null && pSuffix != eSuffix;

    double baseScore;
    if (pBase == eBase) {
      baseScore = 0.92;
    } else {
      baseScore = 0.0;
      // 简称别名命中
      final aliases = _abbreviationAliases[pBase];
      if (aliases != null) {
        for (final full in aliases) {
          final fullBase = _normalizeBaseName(full);
          if (eBase == fullBase) {
            baseScore = max(baseScore, 0.92);
          } else if (eBase.contains(fullBase) || fullBase.contains(eBase)) {
            baseScore = max(baseScore, 0.86);
          }
        }
      }
      // 反向简称（已有科目是简称，输入是全称）
      final revAliases = _abbreviationAliases[eBase];
      if (revAliases != null) {
        for (final full in revAliases) {
          final fullBase = _normalizeBaseName(full);
          if (pBase == fullBase || pBase.contains(fullBase)) {
            baseScore = max(baseScore, 0.86);
          }
        }
      }

      // 包含关系（如“数据结构” vs “数据结构与算法”）
      if (baseScore == 0.0 && (eBase.contains(pBase) || pBase.contains(eBase))) {
        final shorter = min(pBase.length, eBase.length);
        final longer = max(pBase.length, eBase.length);
        if (shorter >= 2) {
          final ratio = shorter / longer;
          baseScore = (0.62 + 0.30 * ratio).clamp(0.0, 0.91);
        }
      }

      if (baseScore == 0.0) {
        // 编辑距离与公共字符覆盖率
        final dist = _levenshtein(pBase, eBase);
        final maxLen = max(pBase.length, eBase.length);
        final levScore = maxLen == 0 ? 0.0 : 1.0 - (dist / maxLen);
        final pSet = pBase.runes.toSet();
        final eSet = eBase.runes.toSet();
        final overlap = pSet.intersection(eSet).length;
        final jaccard = overlap / max(1, pSet.union(eSet).length);
        baseScore = max(levScore, jaccard * 0.88);
      }
    }

    // 双方均带有明确且冲突的身份后缀（如 (一) vs (二) 或 (A) vs (B)）时显著降分至候选阈值以下，
    // 防止不同期次/分班的课程被误合并或误触发绑定（不带后缀的简称如「高数」不受影响，仍走歧义消歧）。
    if (hasSuffixConflict) {
      return min(baseScore * 0.40, 0.38);
    }
    return baseScore;
  }

  static String _normalizeTeacher(String raw) {
    return raw.trim().toLowerCase().replaceAll(_teacherTitleNoiseRx, '');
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
    final pTeacherNorm = _normalizeTeacher(proposedTeacher);
    for (final subj in existingSubjects) {
      var score = computeSubjectSimilarity(proposedName, subj.name);
      final eTeacherNorm = _normalizeTeacher(subj.teacher);
      if (pTeacherNorm.isNotEmpty && eTeacherNorm.isNotEmpty) {
        if (eTeacherNorm.contains(pTeacherNorm) ||
            pTeacherNorm.contains(eTeacherNorm)) {
          score = min(1.0, score + 0.08);
        } else {
          // 教师明确冲突时扣分，避免将不同任课教师的同名课静默自动合并（P1-16）
          score = max(0.0, score - 0.22);
        }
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
      final conflictNames = <String>{};
      if (plan.targetSemesterMode == AiTargetSemesterMode.activeSemester) {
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
      }
      if (conflictNames.isNotEmpty) {
        slot.conflictWarning = '与现有排课冲突：${conflictNames.join('、')}';
      }
    }

    // 2b. 计划内部两两排课时间冲突检测（P1-16）
    for (var i = 0; i < plan.scheduleSlots.length; i++) {
      final a = plan.scheduleSlots[i];
      if (!a.isValid) continue;
      for (var j = i + 1; j < plan.scheduleSlots.length; j++) {
        final b = plan.scheduleSlots[j];
        if (!b.isValid || a.day != b.day) continue;
        final periodOverlap =
            a.startPeriod <= b.endPeriod && a.endPeriod >= b.startPeriod;
        if (!periodOverlap) continue;
        final overlapWeeks = a.activeWeeks
            .where((w) => b.activeWeeks.contains(w))
            .toList();
        if (overlapWeeks.isEmpty) continue;
        final weekTag = '第${overlapWeeks.take(3).join(',')}周';
        final msgForA = '与本批次「${b.subjectName}」($weekTag)冲突';
        final msgForB = '与本批次「${a.subjectName}」($weekTag)冲突';
        a.conflictWarning = a.conflictWarning == null
            ? msgForA
            : '${a.conflictWarning}；$msgForA';
        b.conflictWarning = b.conflictWarning == null
            ? msgForB
            : '${b.conflictWarning}；$msgForB';
      }
    }

    // 3. 校验 DDL / 考试 + ±24h 与已有及本批次内部重复检测
    for (var i = 0; i < plan.taskEvents.length; i++) {
      final item = plan.taskEvents[i];
      if (!item.isValid) {
        item.selected = false;
        continue;
      }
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

      // 计划内部两两重复检测
      if (!item.isPossibleDuplicate) {
        for (var prevIdx = 0; prevIdx < i; prevIdx++) {
          final prev = plan.taskEvents[prevIdx];
          if (!prev.isValid) continue;
          final hoursDiff = t.dueAt.difference(prev.event.dueAt).inHours.abs();
          if (hoursDiff > 24) continue;
          final sim = computeSubjectSimilarity(t.title, prev.event.title);
          if (sim >= 0.72) {
            item.isPossibleDuplicate = true;
            item.duplicateReason = '与本批次「${prev.event.title}」重复（±24h）';
            item.selected = false;
            break;
          }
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

    // 5. 严格校验题目（客观题答案必须在选项键集合中、判断题答案严格为 T/F，修复 P1-16）
    for (final item in plan.quizQuestions) {
      final q = item.question;
      final warning = validateQuizQuestion(q);
      if (warning != null) {
        item.validationWarning = warning;
        item.selected = false;
      }
    }
  }

  /// 校验单道题目的结构与答案一致性，合法返回 null，非法返回错误原因。
  static String? validateQuizQuestion(QuizQuestion q) {
    final stem = q.stem.trim();
    final answer = q.answer.trim();
    if (stem.isEmpty || answer.isEmpty) {
      return '题干或参考答案缺失';
    }
    if (q.kind == QuizQuestionKind.judge) {
      final upper = answer.toUpperCase();
      if (upper != 'T' && upper != 'F') {
        return '判断题答案必须为 T 或 F';
      }
      return null;
    }
    if (q.kind == QuizQuestionKind.single || q.kind == QuizQuestionKind.multi) {
      if (q.options.length < 2) {
        return '客观题缺少有效选项（至少需要 2 个选项）';
      }
      final optionKeys = q.options.keys.map((k) => k.trim().toUpperCase()).toSet();
      final letters = _answerLetterRx
          .allMatches(answer.toUpperCase())
          .map((m) => m.group(0)!)
          .toSet();
      if (letters.isEmpty) {
        return '客观题答案缺少有效选项字母';
      }
      if (q.kind == QuizQuestionKind.single && letters.length != 1) {
        return '单选题只能包含 1 个答案字母';
      }
      final invalidLetters = letters.where((l) => !optionKeys.contains(l)).toList();
      if (invalidLetters.isNotEmpty) {
        return '答案选项 ${invalidLetters.join(',')} 不存在于候选选项中';
      }
    }
    return null;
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

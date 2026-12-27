import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../models/workspace/quiz_question.dart';
import '../../providers/workspace_provider.dart';
import '../../services/quiz_import_parser.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/desktop_window_bar.dart';

/// 课程沉浸刷题与问答闪卡页面（支持单选/多选/判断/闪卡 + 章节筛选 + 自动错题本）。
class QuizSessionPage extends StatefulWidget {
  const QuizSessionPage({
    super.key,
    required this.subjectId,
    required this.subjectName,
    this.wrongOnly = false,
    this.initialChapter,
    this.initialQuestionId,
  });

  final String subjectId;
  final String subjectName;
  final bool wrongOnly;
  final String? initialChapter;
  final String? initialQuestionId;

  @override
  State<QuizSessionPage> createState() => _QuizSessionPageState();
}

class _QuizSessionPageState extends State<QuizSessionPage> {
  final Random _random = Random();
  List<QuizQuestion> _deck = const [];
  int _index = 0;
  int _correct = 0;
  int _wrong = 0;
  int _roundCorrect = 0;
  int _roundWrong = 0;
  int _currentStreak = 0;
  int _bestStreak = 0;
  final Set<String> _roundWrongIds = {};
  bool _roundCompleted = false;
  bool _submitted = false;
  final Set<String> _submittingQuestionIds = {};
  bool _grading = false;
  bool _lastCorrect = false;
  bool _flashcardRevealed = false;
  bool _shortcutsEnabled = true;
  bool _smartOrder = true;
  Set<String> _selected = {};
  String _chapter = '全部';
  late bool _wrongOnly;

  @override
  void initState() {
    super.initState();
    _wrongOnly = widget.wrongOnly;
    _chapter = widget.initialChapter ?? '全部';
    WidgetsBinding.instance.addPostFrameCallback((_) => _initDeck());
  }

  Future<void> _initDeck() async {
    if (!mounted) return;
    final ws = context.read<WorkspaceProvider>();
    if (ws.questionsForSubject(widget.subjectId, wrongOnly: _wrongOnly).isEmpty) {
      await ws.loadSubjectDetail(widget.subjectId);
    }
    if (!mounted) return;
    _buildDeck(pinQuestionId: widget.initialQuestionId);
  }

  void _buildDeck({String? pinQuestionId, Set<String>? onlyQuestionIds}) {
    final ws = context.read<WorkspaceProvider>();
    final source = onlyQuestionIds != null
        ? ws
              .questionsForSubject(widget.subjectId, wrongOnly: false)
              .where((q) => onlyQuestionIds.contains(q.id))
              .toList()
        : ws.questionsForSubject(widget.subjectId, wrongOnly: _wrongOnly);
    var effectiveChapter = onlyQuestionIds != null ? '全部' : _chapter;
    var filtered = effectiveChapter == '全部'
        ? List<QuizQuestion>.from(source)
        : source.where((q) => q.chapter == effectiveChapter).toList();
    // 若当前章节已清空（例如刷完该章全部错题），安全回退到「全部」避免空章死循环
    if (filtered.isEmpty && source.isNotEmpty && effectiveChapter != '全部') {
      effectiveChapter = '全部';
      filtered = List<QuizQuestion>.from(source);
    }
    filtered.shuffle(_random);
    if (_smartOrder && filtered.length > 1) {
      final attempts = ws.attemptsForSubject(widget.subjectId);
      final now = DateTime.now().toUtc();
      // 先洗牌再按智能优先级稳定桶排：错题(1000+) > 到期复习(650+) > 未练新题(450) > 巩固中(260+) > 已掌握(<=100)
      final scoreById = <String, int>{
        for (final q in filtered)
          q.id: attempts[q.id]?.reviewPriorityScore(now) ?? 450,
      };
      filtered.sort(
        (a, b) => (scoreById[b.id] ?? 0).compareTo(scoreById[a.id] ?? 0),
      );
    }
    if (pinQuestionId != null && pinQuestionId.isNotEmpty) {
      final hitIdx = filtered.indexWhere((q) => q.id == pinQuestionId);
      if (hitIdx > 0) {
        final target = filtered.removeAt(hitIdx);
        filtered.insert(0, target);
      }
    }
    setState(() {
      _chapter = effectiveChapter;
      _deck = filtered;
      _index = 0;
      _roundCorrect = 0;
      _roundWrong = 0;
      _currentStreak = 0;
      _bestStreak = 0;
      _roundWrongIds.clear();
      _roundCompleted = false;
      _submitted = false;
      _submittingQuestionIds.clear();
      _flashcardRevealed = false;
      _selected = {};
    });
  }

  QuizQuestion? get _current =>
      _roundCompleted || _deck.isEmpty || _index >= _deck.length
          ? null
          : _deck[_index];

  Future<void> _submitObjective(QuizQuestion question) async {
    if (_submitted ||
        _submittingQuestionIds.contains(question.id) ||
        _selected.isEmpty) {
      return;
    }
    final expected = QuizImportParser.resolveObjectiveExpectedKeys(question);
    final actual = _selected.map((s) => s.trim().toUpperCase()).toSet();
    final isCorrect =
        expected.isNotEmpty &&
        actual.length == expected.length &&
        actual.containsAll(expected);

    setState(() {
      _submitted = true;
      _submittingQuestionIds.add(question.id);
      _lastCorrect = isCorrect;
      if (isCorrect) {
        _correct++;
        _roundCorrect++;
        _currentStreak++;
        if (_currentStreak > _bestStreak) _bestStreak = _currentStreak;
      } else {
        _wrong++;
        _roundWrong++;
        _currentStreak = 0;
        _roundWrongIds.add(question.id);
      }
    });
    try {
      await context.read<WorkspaceProvider>().recordQuizResult(
        subjectId: widget.subjectId,
        questionId: question.id,
        correct: isCorrect,
      );
    } catch (e) {
      if (mounted) {
        AppToast.show(context, '记录答题结果失败：$e', isError: true);
      }
    } finally {
      if (mounted) {
        setState(() => _submittingQuestionIds.remove(question.id));
      }
    }
  }

  Future<void> _gradeFlashcard(QuizQuestion question, bool mastered) async {
    if (_grading) return;
    setState(() {
      _grading = true;
    });
    try {
      await context.read<WorkspaceProvider>().recordQuizResult(
        subjectId: widget.subjectId,
        questionId: question.id,
        correct: mastered,
      );
      if (!mounted) return;
      setState(() {
        if (mastered) {
          _correct++;
          _roundCorrect++;
          _currentStreak++;
          if (_currentStreak > _bestStreak) _bestStreak = _currentStreak;
        } else {
          _wrong++;
          _roundWrong++;
          _currentStreak = 0;
          _roundWrongIds.add(question.id);
        }
        _grading = false;
      });
      _next();
    } catch (e) {
      if (!mounted) return;
      setState(() => _grading = false);
      AppToast.show(context, '记录评分失败：$e', isError: true);
    }
  }

  void _next() {
    if (_index + 1 < _deck.length) {
      setState(() {
        _index++;
        _submitted = false;
        _flashcardRevealed = false;
        _selected = {};
      });
    } else {
      setState(() {
        _roundCompleted = true;
        _submitted = false;
        _flashcardRevealed = false;
        _selected = {};
      });
    }
  }

  /// Windows 桌面端全键盘刷题交互：
  /// A–F / 1–6 / T / F 选答，Space 翻闪卡，Enter / → 下一题或提交，Esc 返回。
  /// 输入框获焦、组合键（Ctrl/Meta/Alt）或用户关闭单键快捷键时自动放行（WCAG 2.1.4）。
  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    final primaryFocusCtx = FocusManager.instance.primaryFocus?.context;
    if (primaryFocusCtx != null &&
        (primaryFocusCtx.widget is EditableText ||
            primaryFocusCtx.findAncestorWidgetOfExactType<EditableText>() !=
                null)) {
      return KeyEventResult.ignored;
    }

    final hw = HardwareKeyboard.instance;
    if (hw.isControlPressed || hw.isMetaPressed || hw.isAltPressed) {
      return KeyEventResult.ignored;
    }

    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.escape) {
      Navigator.of(context).maybePop();
      return KeyEventResult.handled;
    }

    if (!_shortcutsEnabled) return KeyEventResult.ignored;

    final q = _current;
    if (q == null) return KeyEventResult.ignored;

    if (q.isFlashcard) {
      if (_grading) return KeyEventResult.handled;
      if (!_flashcardRevealed) {
        if (key == LogicalKeyboardKey.space ||
            key == LogicalKeyboardKey.enter) {
          setState(() => _flashcardRevealed = true);
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      if (key == LogicalKeyboardKey.digit1 ||
          key == LogicalKeyboardKey.arrowLeft) {
        _gradeFlashcard(q, false);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.digit2 ||
          key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.arrowRight ||
          key == LogicalKeyboardKey.space) {
        _gradeFlashcard(q, true);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    // 客观题（单选/多选/判断）
    if (_submitted) {
      if (key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.space ||
          key == LogicalKeyboardKey.arrowRight) {
        _next();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (q.isMultiple &&
        key == LogicalKeyboardKey.enter &&
        _selected.isNotEmpty) {
      _submitObjective(q);
      return KeyEventResult.handled;
    }

    final entries = q.options.isNotEmpty
        ? q.options.entries.toList()
        : const [MapEntry('T', '正确'), MapEntry('F', '错误')];
    String? matchedKey;
    final digitIndex = switch (key) {
      LogicalKeyboardKey.digit1 => 0,
      LogicalKeyboardKey.digit2 => 1,
      LogicalKeyboardKey.digit3 => 2,
      LogicalKeyboardKey.digit4 => 3,
      LogicalKeyboardKey.digit5 => 4,
      LogicalKeyboardKey.digit6 => 5,
      _ => -1,
    };
    if (digitIndex >= 0 && digitIndex < entries.length) {
      matchedKey = entries[digitIndex].key;
    } else {
      final letter = switch (key) {
        LogicalKeyboardKey.keyA => 'A',
        LogicalKeyboardKey.keyB => 'B',
        LogicalKeyboardKey.keyC => 'C',
        LogicalKeyboardKey.keyD => 'D',
        LogicalKeyboardKey.keyE => 'E',
        LogicalKeyboardKey.keyT => 'T',
        LogicalKeyboardKey.keyF => 'F',
        _ => null,
      };
      if (letter != null) {
        for (final e in entries) {
          if (e.key.toUpperCase() == letter) {
            matchedKey = e.key;
            break;
          }
        }
      }
    }

    if (matchedKey != null) {
      setState(() {
        if (q.isMultiple) {
          if (!_selected.remove(matchedKey)) {
            _selected.add(matchedKey!);
          }
        } else {
          _selected = {matchedKey!};
        }
      });
      if (!q.isMultiple) {
        _submitObjective(q);
      }
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final provider = context.watch<WorkspaceProvider>();
    final allQuestions = provider.questionsForSubject(
      widget.subjectId,
      wrongOnly: _wrongOnly,
    );
    final chapters = <String>{'全部', ...allQuestions.map((q) => q.chapter)};
    final current = _current;

    final desktop = isDesktopSize(MediaQuery.sizeOf(context));
    final scaffold = Scaffold(
      appBar: desktop
          ? null
          : AppBar(
              title: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.subjectName,
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                  Text(
                    _wrongOnly ? '错题攻坚' : '题库刷题',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              actions: [
                Padding(
                  padding: const EdgeInsets.only(right: Gap.lg),
                  child: Row(
                    children: [
                      _StatPill(
                        label: '$_correct',
                        semanticLabel: '已答对 $_correct 题',
                        icon: Icons.check_circle_outline,
                        color: wsColors.done,
                        bg: wsColors.doneBg,
                      ),
                      const SizedBox(width: Gap.sm),
                      _StatPill(
                        label: '$_wrong',
                        semanticLabel: '已答错 $_wrong 题',
                        icon: Icons.cancel_outlined,
                        color: wsColors.urgent,
                        bg: wsColors.urgentBg,
                      ),
                    ],
                  ),
                ),
              ],
            ),
      body: Column(
        children: [
          if (desktop)
            DesktopHeaderBar(
              leading: [
                TextButton.icon(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.arrow_back, size: 15),
                  label: Text(widget.subjectName),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    '/',
                    style: TextStyle(
                      color: cs.onSurfaceVariant.withValues(alpha: 0.5),
                    ),
                  ),
                ),
                Text(
                  _wrongOnly ? '错题攻坚' : '题库刷题',
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              trailing: [
                Semantics(
                  toggled: _shortcutsEnabled,
                  child: IconButton(
                    tooltip: _shortcutsEnabled
                        ? '单键快捷键已开启（点击暂停）'
                        : '单键快捷键已暂停（点击开启）',
                    visualDensity: VisualDensity.compact,
                    iconSize: 18,
                    icon: Icon(
                      _shortcutsEnabled
                          ? Icons.keyboard_outlined
                          : Icons.keyboard_hide_outlined,
                      color: _shortcutsEnabled
                          ? cs.primary
                          : cs.onSurfaceVariant,
                    ),
                    onPressed: () =>
                        setState(() => _shortcutsEnabled = !_shortcutsEnabled),
                  ),
                ),
                const SizedBox(width: Gap.xs),
                _StatPill(
                  label: '$_correct',
                  semanticLabel: '已答对 $_correct 题',
                  icon: Icons.check_circle_outline,
                  color: wsColors.done,
                  bg: wsColors.doneBg,
                ),
                const SizedBox(width: Gap.sm),
                _StatPill(
                  label: '$_wrong',
                  semanticLabel: '已答错 $_wrong 题',
                  icon: Icons.cancel_outlined,
                  color: wsColors.urgent,
                  bg: wsColors.urgentBg,
                ),
              ],
            ),
          Expanded(
            child: ReadableWidth(
        maxWidth: 740,
        padding: const EdgeInsets.all(Gap.xl),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 筛选栏：章节 + 全部/错题
            Wrap(
              spacing: Gap.sm,
              runSpacing: Gap.sm,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilterChip(
                  label: const Text('仅刷错题'),
                  selected: _wrongOnly,
                  onSelected: (v) {
                    setState(() => _wrongOnly = v);
                    _buildDeck();
                  },
                ),
                FilterChip(
                  avatar: Icon(
                    _smartOrder
                        ? Icons.psychology_alt_outlined
                        : Icons.shuffle_rounded,
                    size: 16,
                  ),
                  label: Text(_smartOrder ? '智能优先' : '随机洗牌'),
                  tooltip: '智能优先：按错题 → 间隔到期复习 → 未练新题 → 已掌握排序',
                  selected: _smartOrder,
                  onSelected: (v) {
                    setState(() => _smartOrder = v);
                    _buildDeck();
                  },
                ),
                if (chapters.length > 2)
                  Semantics(
                    label: '按章节筛选题目',
                    child: DropdownButtonHideUnderline(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: Gap.md),
                        decoration: BoxDecoration(
                          color: wsColors.cardBg,
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          border: Border.all(color: wsColors.subtleBorder),
                        ),
                        child: DropdownButton<String>(
                          value: chapters.contains(_chapter) ? _chapter : '全部',
                          isDense: true,
                          items: [
                            for (final c in chapters)
                              DropdownMenuItem(value: c, child: Text(c)),
                          ],
                          onChanged: (v) {
                            if (v == null) return;
                            setState(() => _chapter = v);
                            _buildDeck();
                          },
                        ),
                      ),
                    ),
                  ),
                if (_deck.isNotEmpty)
                  Text(
                    '第 ${_index + 1} / ${_deck.length} 题',
                    style: TextStyle(
                      fontSize: 13,
                      color: cs.onSurfaceVariant,
                      fontFeatures: tabularFigureFeatures,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: Gap.md),
            if (_deck.isNotEmpty)
              ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.full),
                child: LinearProgressIndicator(
                  value: (_index + 1) / _deck.length,
                  minHeight: 4,
                  backgroundColor: cs.surfaceContainerHigh,
                  semanticsLabel: '刷题进度，第 ${_index + 1} 题，共 ${_deck.length} 题',
                ),
              ),
            const SizedBox(height: Gap.xl),

            // 题目主卡片 / 本轮结算页
            Expanded(
              child: _roundCompleted
                  ? _buildRoundSummaryCard(context, cs, wsColors)
                  : current == null
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _wrongOnly
                                ? Icons.verified_outlined
                                : Icons.quiz_outlined,
                            size: 48,
                            color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                          ),
                          const SizedBox(height: Gap.md),
                          Text(
                            _wrongOnly ? '太棒了，当前没有待攻克的错题' : '该课程还没有题目',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              color: cs.onSurface,
                            ),
                          ),
                          const SizedBox(height: Gap.xs),
                          Text(
                            _wrongOnly
                                ? '可以切回全部题库再巩固一遍'
                                : '返回课程空间的「刷题」页即可手动添题或导入 JSON 题库',
                            style: TextStyle(color: cs.onSurfaceVariant),
                          ),
                        ],
                      ),
                    )
                  : SingleChildScrollView(
                      child: _buildQuestionCard(context, current),
                    ),
            ),
            if (desktop && current != null) ...[
              const SizedBox(height: Gap.md),
              Center(
                child: Text(
                  !_shortcutsEnabled
                      ? '单键快捷键已暂停（点击顶栏键盘图标可重新开启）  ·  Esc 返回'
                      : current.isFlashcard
                      ? (_flashcardRevealed
                            ? '快捷键：1 / ← 没记住  ·  2 / Enter / → 已掌握  ·  Esc 返回'
                            : '快捷键：Space / Enter 翻看答案  ·  Esc 返回')
                      : (_submitted
                            ? '快捷键：Enter / Space / → 下一题  ·  Esc 返回'
                            : (current.isMultiple
                                  ? '快捷键：A–${current.options.length > 4 ? current.options.keys.last : 'D'} / 1–${current.options.length > 4 ? current.options.length : 4} 勾选  ·  Enter 提交  ·  Esc 返回'
                                  : '快捷键：A–${current.options.length > 4 ? current.options.keys.last : 'D'} / 1–${current.options.length > 4 ? current.options.length : 4} 直接作答  ·  Esc 返回')),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: cs.onSurfaceVariant.withValues(alpha: 0.75),
                  ),
                ),
              ),
            ],
          ],
        ),
            ),
          ),
        ],
      ),
    );
    if (!desktop) return scaffold;
    return Focus(autofocus: true, onKeyEvent: _handleKeyEvent, child: scaffold);
  }

  Widget _buildQuestionCard(BuildContext context, QuizQuestion q) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final kindLabel = switch (q.kind) {
      QuizQuestionKind.single => '单选题',
      QuizQuestionKind.multi => '多选题',
      QuizQuestionKind.judge => '判断题',
      QuizQuestionKind.flashcard => '问答闪卡',
    };

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(Gap.xl),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                  ),
                  child: Text(
                    kindLabel,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: cs.primary,
                    ),
                  ),
                ),
                const SizedBox(width: Gap.sm),
                Expanded(
                  child: Text(
                    q.chapter,
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Builder(
                  builder: (context) {
                    final attempt = context
                        .watch<WorkspaceProvider>()
                        .attemptsForSubject(widget.subjectId)[q.id];
                    final String badgeText;
                    final Color badgeColor;
                    final Color badgeBg;
                    if (attempt == null) {
                      badgeText = '新题';
                      badgeColor = cs.onSurfaceVariant;
                      badgeBg = cs.surfaceContainerHighest;
                    } else {
                      final tier = attempt.masteryTier();
                      switch (tier) {
                        case QuizMasteryTier.wrong:
                          badgeText = '曾错 ${attempt.wrongCount} 次';
                          badgeColor = wsColors.urgent;
                          badgeBg = wsColors.urgentBg;
                        case QuizMasteryTier.due:
                          badgeText = '到期复习';
                          badgeColor = wsColors.exam;
                          badgeBg = wsColors.examBg;
                        case QuizMasteryTier.learning:
                          badgeText = '巩固中';
                          badgeColor = cs.primary;
                          badgeBg = cs.primary.withValues(alpha: 0.12);
                        case QuizMasteryTier.mastered:
                          badgeText = '已掌握';
                          badgeColor = wsColors.done;
                          badgeBg = wsColors.doneBg;
                      }
                    }
                    return Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: badgeBg,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                      ),
                      child: Text(
                        badgeText,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: badgeColor,
                          fontFeatures: tabularFigureFeatures,
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
            const SizedBox(height: Gap.lg),
            SelectableText(
              q.stem,
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                height: 1.55,
              ),
            ),
            const SizedBox(height: Gap.xl),

            if (q.isFlashcard)
              _buildFlashcardArea(q, cs, wsColors)
            else
              _buildObjectiveArea(q, cs, wsColors),
          ],
        ),
      ),
    );
  }

  Widget _buildFlashcardArea(
    QuizQuestion q,
    ColorScheme cs,
    WorkspaceColors wsColors,
  ) {
    if (!_flashcardRevealed) {
      return OutlinedButton.icon(
        onPressed: () => setState(() => _flashcardRevealed = true),
        icon: const Icon(Icons.flip_outlined, size: 18),
        label: const Text('翻看参考答案'),
        style: OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(vertical: 16),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          liveRegion: true,
          container: true,
          child: Container(
            padding: const EdgeInsets.all(Gap.lg),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(color: wsColors.subtleBorder),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '参考答案',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.primary,
                  ),
                ),
                const SizedBox(height: Gap.sm),
                SelectableText(
                  q.answer,
                  style: const TextStyle(fontSize: 15, height: 1.65),
                ),
                if (q.explanation.isNotEmpty) ...[
                  const SizedBox(height: Gap.md),
                  Text(
                    q.explanation,
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.6,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: Gap.lg),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _grading ? null : () => _gradeFlashcard(q, false),
                icon: Icon(Icons.close, color: wsColors.urgent, size: 18),
                label: Text(
                  '没记住 · 记错题',
                  style: TextStyle(color: wsColors.urgent),
                ),
                style: OutlinedButton.styleFrom(
                  side: BorderSide(color: wsColors.urgent.withValues(alpha: 0.4)),
                  padding: const EdgeInsets.symmetric(vertical: 13),
                ),
              ),
            ),
            const SizedBox(width: Gap.md),
            Expanded(
              child: FilledButton.icon(
                onPressed: _grading ? null : () => _gradeFlashcard(q, true),
                icon: _grading
                    ? const SizedBox(
                        width: 15,
                        height: 15,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.check, size: 18),
                label: Text(_grading ? '保存中…' : '已掌握 · 下一题'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildRoundSummaryCard(
    BuildContext context,
    ColorScheme cs,
    WorkspaceColors wsColors,
  ) {
    final total = _roundCorrect + _roundWrong;
    final accuracy = total == 0 ? 100 : ((_roundCorrect * 100) / total).round();
    final hasRoundWrong = _roundWrongIds.isNotEmpty;

    return Center(
      child: SingleChildScrollView(
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(Gap.xxl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Icon(
                  accuracy >= 80
                      ? Icons.emoji_events_outlined
                      : Icons.task_alt_rounded,
                  size: 46,
                  color: accuracy >= 80 ? wsColors.done : cs.primary,
                ),
                const SizedBox(height: Gap.md),
                Semantics(
                  liveRegion: true,
                  container: true,
                  child: Column(
                    children: [
                      Text(
                        accuracy == 100
                            ? '本轮全对通关！'
                            : (accuracy >= 80 ? '本轮表现很稳！' : '本轮刷题完成'),
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: Gap.xs),
                      Text(
                        hasRoundWrong
                            ? '共完成 $total 题，其中 ${_roundWrongIds.length} 道错题已自动收进错题本'
                            : '共完成 $total 题，知识点掌握扎实！',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 13.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: Gap.xl),
                Row(
                  children: [
                    Expanded(
                      child: _SummaryMetricTile(
                        label: '正确率',
                        value: '$accuracy%',
                        color: accuracy >= 80 ? wsColors.done : cs.primary,
                      ),
                    ),
                    const SizedBox(width: Gap.sm),
                    Expanded(
                      child: _SummaryMetricTile(
                        label: '答对 / 答错',
                        value: '$_roundCorrect / $_roundWrong',
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(width: Gap.sm),
                    Expanded(
                      child: _SummaryMetricTile(
                        label: '最高连胜',
                        value: '$_bestStreak 题',
                        color: wsColors.exam,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Gap.xl),
                Wrap(
                  spacing: Gap.sm,
                  runSpacing: Gap.sm,
                  alignment: WrapAlignment.center,
                  children: [
                    if (hasRoundWrong)
                      FilledButton.icon(
                        onPressed: () {
                          final ids = Set<String>.from(_roundWrongIds);
                          _buildDeck(onlyQuestionIds: ids);
                        },
                        icon: const Icon(Icons.bolt_outlined, size: 18),
                        label: Text('仅复刷本轮错题 (${_roundWrongIds.length})'),
                      ),
                    if (hasRoundWrong)
                      OutlinedButton.icon(
                        onPressed: () => _buildDeck(),
                        icon: const Icon(Icons.shuffle_rounded, size: 17),
                        label: const Text('再来一轮（重新洗牌）'),
                      )
                    else
                      FilledButton.icon(
                        onPressed: () => _buildDeck(),
                        icon: const Icon(Icons.shuffle_rounded, size: 17),
                        label: const Text('再来一轮（重新洗牌）'),
                      ),
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('返回课程空间'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildObjectiveArea(
    QuizQuestion q,
    ColorScheme cs,
    WorkspaceColors wsColors,
  ) {
    final entries = q.options.isNotEmpty
        ? q.options.entries.toList()
        : const [MapEntry('T', '正确'), MapEntry('F', '错误')];
    final expectedKeys = QuizImportParser.resolveObjectiveExpectedKeys(q);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final entry in entries) ...[
          _OptionTile(
            optionKey: entry.key,
            label: entry.value,
            selected: _selected.contains(entry.key),
            submitted: _submitted,
            isCorrectOption: expectedKeys.contains(
              entry.key.trim().toUpperCase(),
            ),
            onTap: _submitted
                ? null
                : () {
                    setState(() {
                      if (q.isMultiple) {
                        if (!_selected.remove(entry.key)) {
                          _selected.add(entry.key);
                        }
                      } else {
                        _selected = {entry.key};
                      }
                    });
                    if (!q.isMultiple) {
                      _submitObjective(q);
                    }
                  },
          ),
          const SizedBox(height: Gap.sm),
        ],
        if (_submitted) ...[
          const SizedBox(height: Gap.sm),
          Semantics(
            liveRegion: true,
            container: true,
            child: Container(
              padding: const EdgeInsets.all(Gap.md),
              decoration: BoxDecoration(
                color: _lastCorrect ? wsColors.doneBg : wsColors.urgentBg,
                borderRadius: BorderRadius.circular(AppRadius.sm),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        _lastCorrect
                            ? Icons.check_circle_outline
                            : Icons.error_outline,
                        size: 18,
                        color: _lastCorrect ? wsColors.done : wsColors.urgent,
                      ),
                      const SizedBox(width: Gap.sm),
                      Expanded(
                        child: Text(
                          _lastCorrect
                              ? '回答正确'
                              : '回答有误 · 正确答案：${q.answer}（已自动加入错题本）',
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            color: _lastCorrect
                                ? wsColors.done
                                : wsColors.urgent,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (q.explanation.isNotEmpty) ...[
                    const SizedBox(height: Gap.xs),
                    Text(
                      q.explanation,
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1.55,
                        color: cs.onSurface,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: Gap.md),
          FilledButton(
            onPressed: _next,
            child: Text(_index + 1 < _deck.length ? '下一题' : '查看本轮结算'),
          ),
        ] else if (q.isMultiple) ...[
          const SizedBox(height: Gap.md),
          FilledButton(
            onPressed: (_selected.isEmpty ||
                    _submittingQuestionIds.contains(q.id))
                ? null
                : () => _submitObjective(q),
            child: const Text('提交多选答案'),
          ),
        ],
      ],
    );
  }
}

class _SummaryMetricTile extends StatelessWidget {
  const _SummaryMetricTile({
    required this.label,
    required this.value,
    required this.color,
  });

  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: Gap.md, vertical: Gap.md),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: ws.subtleBorder),
      ),
      child: Column(
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w700,
              color: color,
              fontFeatures: tabularFigureFeatures,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class _OptionTile extends StatelessWidget {
  const _OptionTile({
    required this.optionKey,
    required this.label,
    required this.selected,
    required this.submitted,
    required this.isCorrectOption,
    required this.onTap,
  });

  final String optionKey;
  final String label;
  final bool selected;
  final bool submitted;
  final bool isCorrectOption;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);

    Color borderColor = ws.subtleBorder;
    Color bgColor = ws.cardBg;
    IconData? statusIcon;
    Color? statusColor;
    String? statusLabel;

    if (submitted) {
      if (isCorrectOption) {
        borderColor = ws.done;
        bgColor = ws.doneBg;
        statusIcon = Icons.check_circle_outline;
        statusColor = ws.done;
        statusLabel = '正确';
      } else if (selected && !isCorrectOption) {
        borderColor = ws.urgent;
        bgColor = ws.urgentBg;
        statusIcon = Icons.cancel_outlined;
        statusColor = ws.urgent;
        statusLabel = '错误';
      }
    } else if (selected) {
      borderColor = cs.primary;
      bgColor = cs.primary.withValues(alpha: 0.08);
    }

    final semanticStatus = statusLabel != null
        ? '，$statusLabel'
        : (selected ? '，已选择' : '');

    return Semantics(
      container: true,
      button: !submitted,
      enabled: !submitted,
      selected: selected,
      label: '选项 $optionKey，$label$semanticStatus',
      child: Material(
        color: bgColor,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: Gap.lg,
              vertical: Gap.md,
            ),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(
                color: borderColor,
                width: (selected || (submitted && isCorrectOption))
                    ? 1.5
                    : 0.75,
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 24,
                  child: Text(
                    '$optionKey.',
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: statusColor ??
                          (selected ? cs.primary : cs.onSurfaceVariant),
                    ),
                  ),
                ),
                Expanded(
                  child: Text(
                    label,
                    style: const TextStyle(fontSize: 15, height: 1.45),
                  ),
                ),
                if (statusIcon != null && statusLabel != null) ...[
                  const SizedBox(width: Gap.sm),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(statusIcon, size: 18, color: statusColor),
                      const SizedBox(width: 4),
                      Text(
                        statusLabel,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: statusColor,
                        ),
                      ),
                    ],
                  ),
                ] else if (!submitted && selected) ...[
                  const SizedBox(width: Gap.sm),
                  Icon(Icons.check_circle, size: 18, color: cs.primary),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _StatPill extends StatelessWidget {
  const _StatPill({
    required this.label,
    required this.semanticLabel,
    required this.icon,
    required this.color,
    required this.bg,
  });

  final String label;
  final String semanticLabel;
  final IconData icon;
  final Color color;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: semanticLabel,
      child: ExcludeSemantics(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(AppRadius.full),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: color),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: color,
                  fontFeatures: tabularFigureFeatures,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

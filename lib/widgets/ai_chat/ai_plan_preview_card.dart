import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../../models/ai/ai_action_plan.dart';
import '../../models/ai/ai_chat_models.dart';
import '../../models/time_slot.dart';
import '../../models/workspace/workspace_models.dart';
import '../../providers/schedule_provider.dart';
import '../../services/ai_target_resolver.dart';
import '../../theme/app_theme.dart';
import '../../utils/constants.dart';
import '../motion_widgets.dart';
import 'ai_markdown_body.dart';

/// 嵌入在 AI 对话消息中的可交互跨模块操作计划预览卡（P1-16 预览确认后写入）。
class AiPlanPreviewCard extends StatefulWidget {
  const AiPlanPreviewCard({
    super.key,
    required this.plan,
    required this.commitStatus,
    this.isCommitting = false,
    this.isUndoing = false,
    this.matchingUndoSnapshot,
    this.onPlanChanged,
    this.onCommit,
    this.onUndo,
    this.onOpenSubject,
  });

  final AiActionPlan plan;
  final AiChatCommitStatus commitStatus;
  final bool isCommitting;
  final bool isUndoing;

  /// 当且仅当当前会话的 `AiUndoHistory.instance.lastSnapshot.value` 与本卡片写入结果匹配时非空。
  final AiUndoSnapshot? matchingUndoSnapshot;

  final ValueChanged<AiActionPlan>? onPlanChanged;
  final VoidCallback? onCommit;
  final VoidCallback? onUndo;
  final ValueChanged<String>? onOpenSubject;

  @override
  State<AiPlanPreviewCard> createState() => _AiPlanPreviewCardState();
}

class _AiPlanPreviewCardState extends State<AiPlanPreviewCard> {
  static const _uuid = Uuid();
  final TextEditingController _newSemesterNameCtrl = TextEditingController();
  final Set<String> _expandedNoteIds = {};

  bool get _isLocked =>
      widget.commitStatus == AiChatCommitStatus.committed ||
      widget.commitStatus == AiChatCommitStatus.undone;

  @override
  void initState() {
    super.initState();
    _newSemesterNameCtrl.text = widget.plan.newSemesterName;
  }

  @override
  void didUpdateWidget(covariant AiPlanPreviewCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.plan != widget.plan &&
        _newSemesterNameCtrl.text != widget.plan.newSemesterName) {
      _newSemesterNameCtrl.text = widget.plan.newSemesterName;
    }
  }

  @override
  void dispose() {
    _newSemesterNameCtrl.dispose();
    super.dispose();
  }

  void _notifyChanged() {
    setState(() {});
    widget.onPlanChanged?.call(widget.plan);
  }

  static List<int> _parseWeeksExpression(String raw) {
    final cleaned = raw
        .replaceAll('，', ',')
        .replaceAll('、', ',')
        .replaceAll('–', '-')
        .replaceAll('—', '-')
        .replaceAll('~', '-')
        .replaceAll('周', '')
        .replaceAll('第', '')
        .trim();
    if (cleaned.isEmpty) return const [];
    final out = <int>{};
    for (final part in cleaned.split(',')) {
      final token = part.trim();
      if (token.isEmpty) continue;
      if (token.contains('-')) {
        final bounds = token.split('-');
        if (bounds.length == 2) {
          final start = int.tryParse(bounds[0].trim());
          final end = int.tryParse(bounds[1].trim());
          if (start != null && end != null) {
            final lo = start <= end ? start : end;
            final hi = start <= end ? end : start;
            for (var w = lo; w <= hi; w++) {
              if (w >= 1 && w <= maxWeekCount) out.add(w);
            }
          }
        }
      } else {
        final w = int.tryParse(token);
        if (w != null && w >= 1 && w <= maxWeekCount) out.add(w);
      }
    }
    return out.toList()..sort();
  }

  static String _formatWeeksForInput(List<int> weeks) {
    if (weeks.isEmpty) return '1-16';
    final sorted = weeks.toSet().toList()..sort();
    final ranges = <String>[];
    var start = sorted.first;
    var prev = sorted.first;
    for (var i = 1; i < sorted.length; i++) {
      final cur = sorted[i];
      if (cur == prev + 1) {
        prev = cur;
      } else {
        ranges.add(start == prev ? '$start' : '$start-$prev');
        start = cur;
        prev = cur;
      }
    }
    ranges.add(start == prev ? '$start' : '$start-$prev');
    return ranges.join(',');
  }

  Future<void> _editSubjectDialog(StagedSubjectOp subject) async {
    final nameCtrl = TextEditingController(text: subject.name);
    String? errorText;
    // UI-03：OwnedControllersScope 在弹窗退场动画完成后释放控制器
    final nextName = await showDialog<String>(
      context: context,
      builder: (ctx) => OwnedControllersScope(
        controllers: [nameCtrl],
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: const Text('修正课程名称'),
            content: TextField(
              controller: nameCtrl,
              autofocus: true,
              decoration: InputDecoration(
                labelText: '课程名称（1–80 字）',
                errorText: errorText,
                isDense: true,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(null),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final v = nameCtrl.text.trim();
                  if (v.isEmpty) {
                    setDialogState(() => errorText = '课程名称不能为空');
                    return;
                  }
                  if (v.length > 80) {
                    setDialogState(() => errorText = '课程名称不能超过 80 字');
                    return;
                  }
                  Navigator.of(ctx).pop(v);
                },
                child: const Text('确认修正'),
              ),
            ],
          ),
        ),
      ),
    );
    if (nextName == null || !mounted) return;
    subject.name = nextName;
    subject.validationWarning = null;
    subject.selected = true;
    _notifyChanged();
  }

  Future<void> _editScheduleSlotDialog(StagedScheduleSlotOp slot) async {
    ScheduleProvider? sched;
    try {
      sched = context.read<ScheduleProvider>();
    } on ProviderNotFoundException {
      sched = null;
    }
    // UI-10：读取实时作息最大节次（兼容 13+ 节或 5 节实验课，不再截断至 12 / 4）
    final liveMaxPeriods = math.min(
      48,
      math.max(
        (sched != null && sched.timeSlots.isNotEmpty)
            ? sched.timeSlots.length
            : defaultTimeSlots.length,
        slot.startPeriod + slot.duration - 1,
      ),
    );
    var selectedDay = slot.day.clamp(1, 7);
    final startCtrl = TextEditingController(
      text: slot.startPeriod.clamp(1, liveMaxPeriods).toString(),
    );
    final durationCtrl = TextEditingController(
      text: slot.duration
          .clamp(1, (liveMaxPeriods - slot.startPeriod + 1).clamp(1, 48))
          .toString(),
    );
    final roomCtrl = TextEditingController(text: slot.room);
    final weeksCtrl = TextEditingController(
      text: _formatWeeksForInput(slot.activeWeeks),
    );
    String? errorText;

    final result =
        await showDialog<
          ({int day, int start, int duration, List<int> weeks, String room})
        >(
          context: context,
          builder: (ctx) => OwnedControllersScope(
            controllers: [startCtrl, durationCtrl, roomCtrl, weeksCtrl],
            builder: (ctx) => StatefulBuilder(
              builder: (ctx, setDialogState) => AlertDialog(
                title: Text('修正排课 · ${slot.subjectName}'),
                content: SizedBox(
                  width: 360,
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        DropdownButtonFormField<int>(
                          initialValue: selectedDay,
                          decoration: const InputDecoration(
                            labelText: '星期',
                            isDense: true,
                          ),
                          items: [
                            for (var d = 1; d <= 7; d++)
                              DropdownMenuItem(
                                value: d,
                                child: Text(weekdayNames[d - 1]),
                              ),
                          ],
                          onChanged: (v) {
                            if (v != null) {
                              setDialogState(() => selectedDay = v);
                            }
                          },
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: startCtrl,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(
                                  labelText: '开始节次',
                                  isDense: true,
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: TextField(
                                controller: durationCtrl,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(
                                  labelText: '持续节数',
                                  isDense: true,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          controller: weeksCtrl,
                          decoration: const InputDecoration(
                            labelText: '上课周次（如 1-16 或 1,3,5）',
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          controller: roomCtrl,
                          decoration: const InputDecoration(
                            labelText: '教室（选填）',
                            isDense: true,
                          ),
                        ),
                        if (errorText != null) ...[
                          const SizedBox(height: 8),
                          Text(
                            errorText!,
                            style: AppTypography.uiStyle(
                              fontSize: 12,
                              color: Theme.of(ctx).colorScheme.error,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(null),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: () {
                      final maxPeriods =
                          (sched != null && sched.timeSlots.isNotEmpty)
                          ? sched.timeSlots.length
                          : liveMaxPeriods;
                      final start = int.tryParse(startCtrl.text.trim());
                      final duration = int.tryParse(durationCtrl.text.trim());
                      final weeks = _parseWeeksExpression(weeksCtrl.text);
                      if (start == null || start < 1 || start > maxPeriods) {
                        setDialogState(
                          () => errorText = '请填写有效的开始节次（1–$maxPeriods）',
                        );
                        return;
                      }
                      if (duration == null ||
                          duration < 1 ||
                          start + duration - 1 > maxPeriods) {
                        setDialogState(
                          () => errorText = '请填写有效的持续节数（不超过第 $maxPeriods 节）',
                        );
                        return;
                      }
                      if (weeks.isEmpty) {
                        setDialogState(
                          () => errorText =
                              '请填写至少一个有效周次（1–$maxAllowedSemesterWeeks，如 1-16 或 8）',
                        );
                        return;
                      }
                      Navigator.of(ctx).pop((
                        day: selectedDay,
                        start: start,
                        duration: duration,
                        weeks: weeks,
                        room: roomCtrl.text.trim(),
                      ));
                    },
                    child: const Text('确认修正'),
                  ),
                ],
              ),
            ),
          ),
        );

    if (result == null || !mounted || result.weeks.isEmpty) return;
    slot.day = result.day;
    slot.startPeriod = result.start;
    slot.duration = result.duration;
    slot.room = result.room;
    slot.activeWeeks = result.weeks;
    slot.validationWarning = null;
    // VER-AI-02 + UI-10：重算调课剩余周次与实时时间冲突告警，绝不静默清空冲突警告
    if (sched != null) {
      if (slot.splitOriginalSlotId != null &&
          slot.splitOriginalSlotId!.isNotEmpty) {
        final origIdx = sched.courses.indexWhere(
          (c) => c.id == slot.splitOriginalSlotId,
        );
        if (origIdx >= 0) {
          final movedSet = result.weeks.toSet();
          slot.splitRemainingWeeks = sched.courses[origIdx].activeWeeks
              .where((w) => !movedSet.contains(w))
              .toList()
            ..sort();
        }
      }
      final movedSet = result.weeks.toSet();
      final conflictCourses = sched.courses.where((c) {
        if (c.id == slot.splitOriginalSlotId) return false;
        if (c.day != slot.day) return false;
        final periodOverlap =
            c.startPeriod < slot.startPeriod + slot.duration &&
            c.startPeriod + c.duration > slot.startPeriod;
        if (!periodOverlap) return false;
        return c.activeWeeks.any(movedSet.contains);
      }).toList();
      slot.conflictWarning = conflictCourses.isEmpty
          ? null
          : '与「${conflictCourses.first.name}」时间冲突';
    } else {
      slot.conflictWarning = null;
    }
    slot.selected = true;
    _notifyChanged();
  }

  static DateTime _clampPickerDate(DateTime dt) {
    final minDate = DateTime(2020, 1, 1);
    final maxDate = DateTime(2035, 12, 31);
    if (dt.isBefore(minDate)) return DateTime.now();
    if (dt.isAfter(maxDate)) return DateTime.now();
    return dt;
  }

  Future<void> _editTaskDialog(StagedTaskEventOp op) async {
    final task = op.event;
    final titleCtrl = TextEditingController(text: task.title);
    final locationCtrl = TextEditingController(text: task.location);
    var selectedKind = task.kind;
    var selectedDue = _clampPickerDate(task.dueAt);
    String? errorText;

    final taskResult =
        await showDialog<({TaskEventKind kind, String title, DateTime due, String location})>(
          context: context,
          builder: (ctx) => OwnedControllersScope(
            controllers: [titleCtrl, locationCtrl],
            builder: (ctx) => StatefulBuilder(
              builder: (ctx, setDialogState) => AlertDialog(
                title: const Text('编辑待办 / 考试'),
                content: SizedBox(
                  width: 360,
                  child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SegmentedButton<TaskEventKind>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(value: TaskEventKind.ddl, label: Text('DDL 作业')),
                      ButtonSegment(value: TaskEventKind.exam, label: Text('考试')),
                    ],
                    selected: {selectedKind},
                    onSelectionChanged: (v) =>
                        setDialogState(() => selectedKind = v.first),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: titleCtrl,
                    decoration: const InputDecoration(
                      labelText: '标题',
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () async {
                            final picked = await showDatePicker(
                              context: ctx,
                              initialDate: _clampPickerDate(selectedDue),
                              firstDate: DateTime(2020),
                              lastDate: DateTime(2035),
                            );
                            if (picked != null) {
                              setDialogState(() {
                                selectedDue = DateTime(
                                  picked.year,
                                  picked.month,
                                  picked.day,
                                  selectedDue.hour,
                                  selectedDue.minute,
                                );
                              });
                            }
                          },
                          icon: const Icon(Icons.calendar_today_outlined, size: 15),
                          label: Text(DateFormat('yyyy-MM-dd').format(selectedDue)),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: () async {
                          final picked = await showTimePicker(
                            context: ctx,
                            initialTime: TimeOfDay.fromDateTime(selectedDue),
                          );
                          if (picked != null) {
                            setDialogState(() {
                              selectedDue = DateTime(
                                selectedDue.year,
                                selectedDue.month,
                                selectedDue.day,
                                picked.hour,
                                picked.minute,
                              );
                            });
                          }
                        },
                        icon: const Icon(Icons.access_time, size: 15),
                        label: Text(DateFormat('HH:mm').format(selectedDue)),
                      ),
                    ],
                  ),
                  if (selectedKind == TaskEventKind.exam) ...[
                    const SizedBox(height: 10),
                    TextField(
                      controller: locationCtrl,
                      decoration: const InputDecoration(
                        labelText: '考场 / 地点（选填）',
                        isDense: true,
                      ),
                    ),
                  ],
                  if (errorText != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      errorText!,
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(ctx).colorScheme.error,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(null),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final t = titleCtrl.text.trim();
                if (t.isEmpty) {
                  setDialogState(() => errorText = '请填写任务或考试标题');
                  return;
                }
                Navigator.of(ctx).pop((
                  kind: selectedKind,
                  title: t,
                  due: selectedDue,
                  location: selectedKind == TaskEventKind.exam
                      ? locationCtrl.text.trim()
                      : '',
                ));
              },
              child: const Text('保存修正'),
            ),
          ],
        ),
      ),
    ),
    );

    if (taskResult == null || !mounted || taskResult.title.isEmpty) return;
    op.event = task.copyWith(
      kind: taskResult.kind,
      title: taskResult.title,
      dueAt: taskResult.due,
      location: taskResult.location,
    );
    op.validationWarning = null;
    op.selected = true;
    _notifyChanged();
  }

  Future<void> _editNoteDialog(StagedCourseNoteOp op) async {
    final note = op.note;
    final titleCtrl = TextEditingController(text: note.title);
    final mdCtrl = TextEditingController(text: note.markdown);
    String? errorText;

    final noteResult = await showDialog<({String title, String md})>(
      context: context,
      builder: (ctx) => OwnedControllersScope(
        controllers: [titleCtrl, mdCtrl],
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: const Text('编辑课程速记'),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: titleCtrl,
                      decoration: const InputDecoration(
                        labelText: '速记标题',
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: mdCtrl,
                      minLines: 4,
                      maxLines: 10,
                      decoration: const InputDecoration(
                        labelText: 'Markdown 正文',
                        alignLabelWithHint: true,
                      ),
                    ),
                    if (errorText != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        errorText!,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(ctx).colorScheme.error,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(null),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final t = titleCtrl.text.trim();
                  final m = mdCtrl.text.trim();
                  if (t.isEmpty) {
                    setDialogState(() => errorText = '速记标题不能为空');
                    return;
                  }
                  if (m.isEmpty) {
                    setDialogState(() => errorText = '速记正文不能为空');
                    return;
                  }
                  Navigator.of(ctx).pop((title: t, md: m));
                },
                child: const Text('保存修正'),
              ),
            ],
          ),
        ),
      ),
    );

    if (noteResult == null ||
        !mounted ||
        noteResult.title.isEmpty ||
        noteResult.md.isEmpty) {
      return;
    }
    op.note = note.copyWith(title: noteResult.title, markdown: noteResult.md);
    op.validationWarning = null;
    op.selected = true;
    _notifyChanged();
  }

  Future<void> _editQuizDialog(StagedQuizQuestionOp op) async {
    final q = op.question;
    final stemCtrl = TextEditingController(text: q.stem);
    final chapterCtrl = TextEditingController(text: q.chapter);
    final answerCtrl = TextEditingController(text: q.answer);
    final explanationCtrl = TextEditingController(text: q.explanation);
    final optionCtrls = <String, TextEditingController>{
      for (final e in q.options.entries) e.key: TextEditingController(text: e.value),
    };
    if ((q.kind == QuizQuestionKind.single || q.kind == QuizQuestionKind.multi) &&
        optionCtrls.isEmpty) {
      for (final k in const ['A', 'B', 'C', 'D']) {
        optionCtrls[k] = TextEditingController();
      }
    }
    String? errorText;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => OwnedControllersScope(
        controllers: [
          stemCtrl,
          chapterCtrl,
          answerCtrl,
          explanationCtrl,
          ...optionCtrls.values,
        ],
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('编辑待入库题目'),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: chapterCtrl,
                    decoration: const InputDecoration(
                      labelText: '章节（选填）',
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: stemCtrl,
                    minLines: 2,
                    maxLines: 5,
                    decoration: const InputDecoration(
                      labelText: '题干',
                      alignLabelWithHint: true,
                    ),
                  ),
                  if (q.kind == QuizQuestionKind.single ||
                      q.kind == QuizQuestionKind.multi) ...[
                    const SizedBox(height: 10),
                    for (final entry in optionCtrls.entries) ...[
                      TextField(
                        controller: entry.value,
                        decoration: InputDecoration(
                          labelText: '选项 ${entry.key}',
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 6),
                    ],
                  ],
                  const SizedBox(height: 8),
                  TextField(
                    controller: answerCtrl,
                    decoration: InputDecoration(
                      labelText: q.kind == QuizQuestionKind.judge
                          ? '答案（填 T 或 F）'
                          : q.kind == QuizQuestionKind.flashcard
                          ? '参考答案'
                          : '标准答案（如 A 或 AB）',
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: explanationCtrl,
                    minLines: 2,
                    maxLines: 4,
                    decoration: const InputDecoration(
                      labelText: '解析（选填）',
                      alignLabelWithHint: true,
                    ),
                  ),
                  if (errorText != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      errorText!,
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(ctx).colorScheme.error,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final nextOpts = <String, String>{};
                if (q.kind == QuizQuestionKind.judge) {
                  nextOpts.addAll(const {'T': '正确', 'F': '错误'});
                } else if (q.kind == QuizQuestionKind.single ||
                    q.kind == QuizQuestionKind.multi) {
                  for (final e in optionCtrls.entries) {
                    final v = e.value.text.trim();
                    if (v.isNotEmpty) nextOpts[e.key] = v;
                  }
                }
                final candidate = q.copyWith(
                  chapter: chapterCtrl.text.trim().isEmpty
                      ? '未分章'
                      : chapterCtrl.text.trim(),
                  stem: stemCtrl.text.trim(),
                  options: nextOpts,
                  answer: q.kind == QuizQuestionKind.flashcard
                      ? answerCtrl.text.trim()
                      : answerCtrl.text.trim().toUpperCase(),
                  explanation: explanationCtrl.text.trim(),
                );
                final issue = AiTargetResolver.validateQuizQuestion(candidate);
                if (issue != null) {
                  setDialogState(() => errorText = issue);
                  return;
                }
                op.question = candidate;
                Navigator.of(ctx).pop(true);
              },
              child: const Text('保存修正'),
            ),
          ],
        ),
      ),
    ),
    );

    if (confirmed != true || !mounted) return;
    op.validationWarning = null;
    op.selected = true;
    _notifyChanged();
  }

  String? _resolvePrimarySubjectId(AiActionPlan plan) {
    for (final s in plan.subjects) {
      if (s.selected && s.isValid && s.subjectId.isNotEmpty) return s.subjectId;
    }
    for (final s in plan.scheduleSlots) {
      if (s.selected && s.isValid && s.subjectId.isNotEmpty) return s.subjectId;
    }
    for (final t in plan.taskEvents) {
      if (t.selected &&
          t.isValid &&
          t.event.subjectId != null &&
          t.event.subjectId!.isNotEmpty) {
        return t.event.subjectId;
      }
    }
    for (final n in plan.courseNotes) {
      if (n.selected && n.isValid && n.note.subjectId.isNotEmpty) {
        return n.note.subjectId;
      }
    }
    for (final q in plan.quizQuestions) {
      if (q.selected && q.isValid && q.question.subjectId.isNotEmpty) {
        return q.question.subjectId;
      }
    }
    for (final r in plan.subjectResolutions) {
      if (r.assignedSubjectId.isNotEmpty) return r.assignedSubjectId;
    }
    return null;
  }

  String _deriveCommitSummary(AiActionPlan plan) {
    final sCount = plan.subjects.where((e) => e.selected && e.isValid).length;
    final slotCount =
        plan.scheduleSlots.where((e) => e.selected && e.isValid).length;
    final taskCount =
        plan.taskEvents.where((e) => e.selected && e.isValid).length;
    final noteCount =
        plan.courseNotes.where((e) => e.selected && e.isValid).length;
    final quizCount =
        plan.quizQuestions.where((e) => e.selected && e.isValid).length;

    final parts = <String>[
      if (sCount > 0) '$sCount 门课程',
      if (slotCount > 0) '$slotCount 节排课',
      if (taskCount > 0) '$taskCount 条待办',
      if (noteCount > 0) '$noteCount 篇速记',
      if (quizCount > 0) '$quizCount 道题',
    ];
    if (parts.isEmpty) return '已写入工作台';
    return '已写入：${parts.join(' · ')}';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final plan = widget.plan;
    final primarySubjectId = _resolvePrimarySubjectId(plan);

    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: wsColors.cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: widget.commitStatus == AiChatCommitStatus.committed
              ? wsColors.done.withValues(alpha: 0.45)
              : wsColors.subtleBorder,
          width: 0.9,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 轻量审阅清单头（自然文字说明已放在卡片上方，这里只保留清晰的审阅标题、标签与目标学期切换）
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.fact_check_outlined,
                    size: 16,
                    color: cs.primary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '待审阅写入清单',
                    style: AppTypography.uiStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                    ),
                  ),
                ],
              ),
              _PlanTag(
                label: plan.workflowKind.label,
                color: cs.primary,
              ),
              Text(
                '共 ${plan.totalCount} 项',
                style: AppTypography.uiStyle(
                  fontSize: 12,
                  color: cs.onSurfaceVariant,
                  fontFeatures: tabularFigureFeatures,
                ),
              ),
            ],
          ),
          if (plan.scheduleSlots.isNotEmpty ||
              plan.workflowKind == AiWorkflowKind.timetableImport) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: cs.surfaceContainerLow,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: wsColors.subtleBorder,
                  width: 0.75,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '写入目标：',
                        style: AppTypography.uiStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      ChoiceChip(
                        label: Text(
                          '合并到「${plan.activeSemesterName}」',
                          style: AppTypography.uiStyle(fontSize: 11.5),
                        ),
                        visualDensity: VisualDensity.compact,
                        selected:
                            plan.targetSemesterMode ==
                            AiTargetSemesterMode.activeSemester,
                        onSelected: _isLocked
                            ? null
                            : (_) {
                                plan.targetSemesterMode =
                                    AiTargetSemesterMode.activeSemester;
                                _notifyChanged();
                              },
                      ),
                      ChoiceChip(
                        label: Text(
                          '新建课表集',
                          style: AppTypography.uiStyle(fontSize: 11.5),
                        ),
                        visualDensity: VisualDensity.compact,
                        selected:
                            plan.targetSemesterMode ==
                            AiTargetSemesterMode.createNewSemester,
                        onSelected: _isLocked
                            ? null
                            : (_) {
                                plan.targetSemesterMode =
                                    AiTargetSemesterMode.createNewSemester;
                                _notifyChanged();
                              },
                      ),
                    ],
                  ),
                  if (plan.targetSemesterMode ==
                      AiTargetSemesterMode.createNewSemester) ...[
                    const SizedBox(height: 8),
                    TextField(
                      controller: _newSemesterNameCtrl,
                      enabled: !_isLocked,
                      onChanged: (v) {
                        plan.newSemesterName = v;
                        widget.onPlanChanged?.call(plan);
                      },
                      style: AppTypography.uiStyle(fontSize: 13),
                      decoration: const InputDecoration(
                        labelText: '新课表集 / 学期名称',
                        isDense: true,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],

          if (plan.truncationNotes.isNotEmpty || plan.warnings.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: wsColors.exam.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: wsColors.exam.withValues(alpha: 0.3),
                  width: 0.75,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final note in [...plan.truncationNotes, ...plan.warnings])
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 1.5),
                      child: Text(
                        '• $note',
                        style: AppTypography.uiStyle(
                          fontSize: 12,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],

          if (plan.targetSemesterMode == AiTargetSemesterMode.activeSemester &&
              plan.subjectResolutions.any((r) => r.isAmbiguous)) ...[
            const SizedBox(height: 10),
            _buildDisambiguationBanner(context, plan),
          ],

          if (plan.isEmpty) ...[
            const SizedBox(height: 16),
            Center(
              child: Text(
                '未能从本条输入中提取出可写入的课程、日程、速记或题目',
                style: AppTypography.uiStyle(
                  fontSize: 12.5,
                  color: cs.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ),
          ],

          if (plan.subjects.isNotEmpty) ...[
            const SizedBox(height: 12),
            _PlanSectionHeader(
              title: '课程科目',
              count: plan.subjects.length,
              selectedCount:
                  plan.subjects.where((e) => e.selected && e.isValid).length,
              enabled: !_isLocked,
              onToggleAll: (v) {
                for (final e in plan.subjects) {
                  if (e.isValid) e.selected = v;
                }
                _notifyChanged();
              },
            ),
            const SizedBox(height: 6),
            for (final s in plan.subjects) _buildSubjectCard(context, s),
          ],

          if (plan.scheduleSlots.isNotEmpty) ...[
            const SizedBox(height: 12),
            _PlanSectionHeader(
              title: '排课与调课',
              count: plan.scheduleSlots.length,
              selectedCount: plan.scheduleSlots
                  .where((e) => e.selected && e.isValid)
                  .length,
              enabled: !_isLocked,
              onToggleAll: (v) {
                for (final e in plan.scheduleSlots) {
                  if (e.isValid) e.selected = v;
                }
                _notifyChanged();
              },
            ),
            const SizedBox(height: 6),
            for (final slot in plan.scheduleSlots)
              _buildSlotCard(context, slot),
          ],

          if (plan.taskEvents.isNotEmpty) ...[
            const SizedBox(height: 12),
            _PlanSectionHeader(
              title: 'DDL 与考试',
              count: plan.taskEvents.length,
              selectedCount:
                  plan.taskEvents.where((e) => e.selected && e.isValid).length,
              enabled: !_isLocked,
              onToggleAll: (v) {
                for (final e in plan.taskEvents) {
                  if (e.isValid) e.selected = v;
                }
                _notifyChanged();
              },
            ),
            const SizedBox(height: 6),
            for (final task in plan.taskEvents) _buildTaskCard(context, task),
          ],

          if (plan.courseNotes.isNotEmpty) ...[
            const SizedBox(height: 12),
            _PlanSectionHeader(
              title: 'Markdown 速记',
              count: plan.courseNotes.length,
              selectedCount:
                  plan.courseNotes.where((e) => e.selected && e.isValid).length,
              enabled: !_isLocked,
              onToggleAll: (v) {
                for (final e in plan.courseNotes) {
                  if (e.isValid) e.selected = v;
                }
                _notifyChanged();
              },
            ),
            const SizedBox(height: 6),
            for (final note in plan.courseNotes) _buildNoteCard(context, note),
          ],

          if (plan.quizQuestions.isNotEmpty) ...[
            const SizedBox(height: 12),
            _PlanSectionHeader(
              title: '章节测验题库',
              count: plan.quizQuestions.length,
              selectedCount: plan.quizQuestions
                  .where((e) => e.selected && e.isValid)
                  .length,
              enabled: !_isLocked,
              onToggleAll: (v) {
                for (final e in plan.quizQuestions) {
                  if (e.isValid) e.selected = v;
                }
                _notifyChanged();
              },
            ),
            const SizedBox(height: 6),
            for (final quiz in plan.quizQuestions)
              _buildQuizCard(context, quiz),
          ],

          const SizedBox(height: 12),
          Divider(color: wsColors.subtleBorder),
          const SizedBox(height: 10),
          _buildActionFooter(context, plan, primarySubjectId),
        ],
      ),
    );
  }

  Widget _buildDisambiguationBanner(BuildContext context, AiActionPlan plan) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final ambiguous = plan.subjectResolutions
        .where((r) => r.isAmbiguous)
        .toList();

    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: wsColors.exam.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(9),
        border: Border.all(
          color: wsColors.exam.withValues(alpha: 0.45),
          width: 0.9,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(Icons.help_outline, size: 16, color: wsColors.exam),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  plan.hasUnresolvedAmbiguity
                      ? '请先确认以下课程的归属科目（确认后即可写入）'
                      : '已完成全部课程归属确认（可随时切换）',
                  style: AppTypography.uiStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurface,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final res in ambiguous) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '材料中的「${res.proposedName}」归属到：',
                    style: AppTypography.uiStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final cand in res.candidates)
                        ChoiceChip(
                          label: Text(
                            '已有：${cand.name} (${(cand.score * 100).round()}%)',
                            style: AppTypography.uiStyle(fontSize: 11.5),
                          ),
                          visualDensity: VisualDensity.compact,
                          selected:
                              res.userConfirmed &&
                              !res.createNew &&
                              res.matchedSubjectId == cand.subjectId,
                          onSelected: _isLocked
                              ? null
                              : (_) {
                                  plan.resolveSubjectTarget(
                                    res.key,
                                    existingCandidate: cand,
                                    newUuidIfCreate: _uuid.v4(),
                                  );
                                  _notifyChanged();
                                },
                        ),
                      ChoiceChip(
                        label: Text(
                          '新建科目：${res.proposedName}',
                          style: AppTypography.uiStyle(fontSize: 11.5),
                        ),
                        visualDensity: VisualDensity.compact,
                        selected: res.userConfirmed && res.createNew,
                        onSelected: _isLocked
                            ? null
                            : (_) {
                                plan.resolveSubjectTarget(
                                  res.key,
                                  existingCandidate: null,
                                  newUuidIfCreate: _uuid.v4(),
                                );
                                _notifyChanged();
                              },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSubjectCard(BuildContext context, StagedSubjectOp s) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    return _StagedCardShell(
      selected: s.selected,
      enabled: !_isLocked && s.isValid,
      onChanged: (v) {
        s.selected = v;
        _notifyChanged();
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        color: intToColor(s.colorValue),
                        shape: BoxShape.circle,
                      ),
                    ),
                    Text(
                      s.name,
                      style: AppTypography.uiStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    _PlanTag(
                      label: s.isNew ? '新建科目' : '复用已有 · 补充信息',
                      color: s.isNew ? cs.primary : wsColors.done,
                    ),
                    if (s.sourceFile != null)
                      _PlanTag(
                        label: '来源: ${s.sourceFile}',
                        color: cs.onSurfaceVariant,
                      ),
                    if (s.validationWarning != null)
                      _PlanTag(
                        label: '需修正：${s.validationWarning}',
                        color: cs.error,
                      ),
                  ],
                ),
              ),
              if (!_isLocked && s.validationWarning != null)
                IconButton(
                  tooltip: '修正课程名称',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: () => _editSubjectDialog(s),
                ),
            ],
          ),
          if (s.teacher.isNotEmpty || s.note.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              [
                if (s.teacher.isNotEmpty) '教师：${s.teacher}',
                if (s.note.isNotEmpty) s.note,
              ].join(' · '),
              style: AppTypography.uiStyle(
                fontSize: 12,
                color: cs.onSurfaceVariant,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSlotCard(BuildContext context, StagedScheduleSlotOp slot) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final dayLabel = slot.day >= 1 && slot.day <= 7
        ? weekdayNames[slot.day - 1]
        : '周?';
    final weeksLabel = slot.activeWeeks.isEmpty
        ? '无周次'
        : '第 ${slot.activeWeeks.first}–${slot.activeWeeks.last} 周（共${slot.activeWeeks.length}周）';

    return _StagedCardShell(
      selected: slot.selected,
      enabled: !_isLocked && slot.isValid,
      onChanged: (v) {
        slot.selected = v;
        _notifyChanged();
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      slot.subjectName,
                      style: AppTypography.uiStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    _PlanTag(
                      label: slot.isReschedule ? '调课变更' : '新增排课',
                      color: slot.isReschedule ? wsColors.exam : cs.primary,
                    ),
                    if (slot.sourceFile != null)
                      _PlanTag(
                        label: '来源: ${slot.sourceFile}',
                        color: cs.onSurfaceVariant,
                      ),
                  ],
                ),
              ),
              if (!_isLocked)
                IconButton(
                  tooltip: '修改排课时间与周次',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: () => _editScheduleSlotDialog(slot),
                ),
            ],
          ),
          if (slot.beforeSummary != null) ...[
            const SizedBox(height: 3),
            Text(
              slot.beforeSummary!,
              style: AppTypography.uiStyle(
                fontSize: 11.5,
                color: cs.onSurfaceVariant,
                decoration: TextDecoration.lineThrough,
              ),
            ),
          ],
          const SizedBox(height: 3),
          Text(
            '$dayLabel · 第 ${slot.startPeriod}-${slot.endPeriod} 节'
            '${slot.room.isNotEmpty ? ' · ${slot.room}' : ''} · $weeksLabel',
            style: AppTypography.uiStyle(fontSize: 12.5),
          ),
          if (slot.conflictWarning != null) ...[
            const SizedBox(height: 4),
            Text(
              '⚠ ${slot.conflictWarning}',
              style: AppTypography.uiStyle(
                fontSize: 11.5,
                color: wsColors.exam,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          if (slot.validationWarning != null) ...[
            const SizedBox(height: 4),
            Text(
              '需修正：${slot.validationWarning}（点击右上角编辑补全即可勾选）',
              style: AppTypography.uiStyle(fontSize: 11.5, color: cs.error),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTaskCard(BuildContext context, StagedTaskEventOp op) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final task = op.event;
    final isExam = task.kind == TaskEventKind.exam;

    return _StagedCardShell(
      selected: op.selected,
      enabled: !_isLocked && op.isValid,
      onChanged: (v) {
        op.selected = v;
        _notifyChanged();
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: _isLocked
                    ? null
                    : () {
                        op.event = task.copyWith(
                          kind: isExam ? TaskEventKind.ddl : TaskEventKind.exam,
                        );
                        _notifyChanged();
                      },
                child: _PlanTag(
                  label: isExam ? '考试 ⇄' : 'DDL ⇄',
                  color: isExam ? wsColors.urgent : cs.primary,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  task.title,
                  style: AppTypography.uiStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (!_isLocked) ...[
                IconButton(
                  tooltip: '编辑待办 / 考试',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: () => _editTaskDialog(op),
                ),
                IconButton(
                  tooltip: '调整截止日期',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.edit_calendar_outlined),
                  onPressed: () async {
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: _clampPickerDate(task.dueAt),
                      firstDate: DateTime(2020),
                      lastDate: DateTime(2035),
                    );
                    if (picked != null && mounted) {
                      op.event = task.copyWith(
                        dueAt: DateTime(
                          picked.year,
                          picked.month,
                          picked.day,
                          task.dueAt.hour,
                          task.dueAt.minute,
                        ),
                      );
                      // 用户手动确认截止日期后，解除缺失日期的校验锁并默认勾选
                      if (op.validationWarning != null &&
                          op.event.title.trim().isNotEmpty &&
                          (op.validationWarning!.contains('截止时间') ||
                              op.validationWarning!.contains('日期'))) {
                        op.validationWarning = null;
                        op.selected = true;
                      }
                      _notifyChanged();
                    }
                  },
                ),
              ],
            ],
          ),
          const SizedBox(height: 2),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                DateFormat('yyyy-MM-dd HH:mm').format(task.dueAt),
                style: AppTypography.uiStyle(
                  fontSize: 12,
                  color: cs.onSurfaceVariant,
                  fontFeatures: tabularFigureFeatures,
                ),
              ),
              if (op.subjectName != null)
                _PlanTag(label: op.subjectName!, color: cs.onSurfaceVariant),
              if (task.location.isNotEmpty)
                Text(
                  '@${task.location}',
                  style: AppTypography.uiStyle(
                    fontSize: 12,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              if (op.isPossibleDuplicate)
                _PlanTag(label: '疑似重复 · 默认未勾选', color: wsColors.exam),
              if (op.validationWarning != null)
                _PlanTag(label: '需修正：${op.validationWarning}', color: cs.error),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildNoteCard(BuildContext context, StagedCourseNoteOp op) {
    final cs = Theme.of(context).colorScheme;
    final note = op.note;
    final expanded = _expandedNoteIds.contains(op.id);

    return _StagedCardShell(
      selected: op.selected,
      enabled: !_isLocked && op.isValid,
      onChanged: (v) {
        op.selected = v;
        _notifyChanged();
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      note.title,
                      style: AppTypography.uiStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    _PlanTag(label: op.subjectName, color: cs.onSurfaceVariant),
                    if (note.isPinned) _PlanTag(label: '置顶', color: cs.primary),
                    if (op.validationWarning != null)
                      _PlanTag(
                        label: '需修正：${op.validationWarning}',
                        color: cs.error,
                      ),
                  ],
                ),
              ),
              if (!_isLocked) ...[
                IconButton(
                  tooltip: '编辑速记内容',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: () => _editNoteDialog(op),
                ),
                IconButton(
                  tooltip: note.isPinned ? '取消置顶' : '设为置顶',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: Icon(
                    note.isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                    color: note.isPinned ? cs.primary : cs.onSurfaceVariant,
                  ),
                  onPressed: () {
                    op.note = note.copyWith(isPinned: !note.isPinned);
                    _notifyChanged();
                  },
                ),
              ],
              IconButton(
                tooltip: expanded ? '收起正文' : '展开正文预览',
                visualDensity: VisualDensity.compact,
                iconSize: 17,
                icon: Icon(expanded ? Icons.expand_less : Icons.expand_more),
                onPressed: () => setState(() {
                  if (expanded) {
                    _expandedNoteIds.remove(op.id);
                  } else {
                    _expandedNoteIds.add(op.id);
                  }
                }),
              ),
            ],
          ),
          if (expanded)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: AiMarkdownBody(
                markdown: note.markdown,
                fontSize: 13,
                selectable: false,
              ),
            )
          else
            Text(
              note.markdown,
              style: AppTypography.uiStyle(
                fontSize: 12,
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          if (op.validationWarning != null) ...[
            const SizedBox(height: 4),
            Text(
              '该篇速记内容不完整，确认写入时将自动跳过；其余勾选项不受影响',
              style: AppTypography.uiStyle(
                fontSize: 11,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildQuizCard(BuildContext context, StagedQuizQuestionOp op) {
    final cs = Theme.of(context).colorScheme;
    final q = op.question;
    final kindLabel = switch (q.kind) {
      QuizQuestionKind.single => '单选',
      QuizQuestionKind.multi => '多选',
      QuizQuestionKind.judge => '判断',
      QuizQuestionKind.flashcard => '闪卡',
    };

    return _StagedCardShell(
      selected: op.selected,
      enabled: !_isLocked && op.isValid,
      onChanged: (v) {
        op.selected = v;
        _notifyChanged();
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _PlanTag(label: kindLabel, color: cs.primary),
                    _PlanTag(label: q.chapter, color: cs.onSurfaceVariant),
                    _PlanTag(label: op.subjectName, color: cs.onSurfaceVariant),
                    if (op.validationWarning != null)
                      _PlanTag(
                        label: '需修正：${op.validationWarning}',
                        color: cs.error,
                      ),
                  ],
                ),
              ),
              if (!_isLocked)
                IconButton(
                  tooltip: '编辑题目',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: () => _editQuizDialog(op),
                ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            q.stem,
            style: AppTypography.uiStyle(
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
          if (q.options.isNotEmpty) ...[
            const SizedBox(height: 4),
            for (final entry in q.options.entries)
              Text(
                '${entry.key}. ${entry.value}',
                style: AppTypography.uiStyle(
                  fontSize: 12,
                  color: cs.onSurfaceVariant,
                ),
              ),
          ],
          const SizedBox(height: 4),
          Text(
            '答案：${q.answer}${q.explanation.isNotEmpty ? ' · ${q.explanation}' : ''}',
            style: AppTypography.uiStyle(
              fontSize: 11.5,
              color: cs.primary,
              fontWeight: FontWeight.w500,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          if (op.validationWarning != null) ...[
            const SizedBox(height: 4),
            Text(
              '该题校验未通过，确认写入时将自动跳过；其余勾选项不受影响',
              style: AppTypography.uiStyle(
                fontSize: 11,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActionFooter(
    BuildContext context,
    AiActionPlan plan,
    String? primarySubjectId,
  ) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);

    if (widget.commitStatus == AiChatCommitStatus.committed) {
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: wsColors.doneBg,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: wsColors.done.withValues(alpha: 0.35),
                width: 0.75,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.check_circle_outline, size: 15, color: wsColors.done),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    _deriveCommitSummary(plan),
                    style: AppTypography.uiStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: wsColors.done,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (widget.matchingUndoSnapshot != null && widget.onUndo != null)
                OutlinedButton.icon(
                  onPressed: widget.isUndoing ? null : widget.onUndo,
                  icon: widget.isUndoing
                      ? const SizedBox(
                          width: 13,
                          height: 13,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.undo_rounded, size: 15),
                  label: Text(widget.isUndoing ? '撤销中…' : '撤销本次写入'),
                ),
              if (primarySubjectId != null && widget.onOpenSubject != null)
                FilledButton.tonalIcon(
                  onPressed: () => widget.onOpenSubject!(primarySubjectId),
                  icon: const Icon(Icons.auto_stories_outlined, size: 15),
                  label: const Text('查看课程空间'),
                ),
            ],
          ),
        ],
      );
    }

    if (widget.commitStatus == AiChatCommitStatus.undone) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: wsColors.subtleBorder, width: 0.75),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.history_rounded, size: 15, color: cs.onSurfaceVariant),
            const SizedBox(width: 6),
            Text(
              '已撤销本次写入',
              style: AppTypography.uiStyle(
                fontSize: 12,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }

    final disabled =
        widget.isCommitting ||
        plan.hasUnresolvedAmbiguity ||
        plan.selectedCount == 0 ||
        widget.onCommit == null;

    final hasInvalidItems =
        plan.subjects.any((e) => !e.isValid) ||
        plan.scheduleSlots.any((e) => !e.isValid) ||
        plan.taskEvents.any((e) => !e.isValid) ||
        plan.courseNotes.any((e) => !e.isValid) ||
        plan.quizQuestions.any((e) => !e.isValid);
    final footerHint = plan.hasUnresolvedAmbiguity
        ? '请先在上方确认模糊课程的归属科目'
        : (plan.selectedCount == 0
              ? (hasInvalidItems
                    ? '待修正项需先点击编辑补全，或勾选其他有效条目后写入'
                    : '请至少勾选 1 项后再确认写入')
              : '预览确认后再落库，写入后支持一键撤销');

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          footerHint,
          style: AppTypography.uiStyle(
            fontSize: 11.5,
            color: cs.onSurfaceVariant,
          ),
        ),
        FilledButton.icon(
          onPressed: disabled ? null : widget.onCommit,
          icon: widget.isCommitting
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.check_rounded, size: 16),
          label: Text(
            plan.hasUnresolvedAmbiguity
                ? '请先确认归属科目'
                : '确认写入 (${plan.selectedCount} 项)',
          ),
        ),
      ],
    );
  }
}

class _PlanSectionHeader extends StatelessWidget {
  const _PlanSectionHeader({
    required this.title,
    required this.count,
    required this.selectedCount,
    required this.enabled,
    required this.onToggleAll,
  });

  final String title;
  final int count;
  final int selectedCount;
  final bool enabled;
  final ValueChanged<bool> onToggleAll;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final allSelected = selectedCount == count && count > 0;
    return Row(
      children: [
        Expanded(
          child: Text(
            '$title（$selectedCount/$count）',
            style: AppTypography.uiStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: cs.onSurface,
              fontFeatures: tabularFigureFeatures,
            ),
          ),
        ),
        if (enabled)
          TextButton(
            onPressed: () => onToggleAll(!allSelected),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
            ),
            child: Text(
              allSelected ? '取消全选' : '全选',
              style: AppTypography.uiStyle(fontSize: 11.5),
            ),
          ),
      ],
    );
  }
}

class _StagedCardShell extends StatelessWidget {
  const _StagedCardShell({
    required this.selected,
    required this.enabled,
    required this.onChanged,
    required this.child,
  });

  final bool selected;
  final bool enabled;
  final ValueChanged<bool> onChanged;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 7),
      padding: const EdgeInsets.fromLTRB(6, 8, 10, 8),
      decoration: BoxDecoration(
        color: selected
            ? cs.surfaceContainerLowest
            : wsColors.sidebarBg.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: selected
              ? cs.primary.withValues(alpha: 0.32)
              : wsColors.subtleBorder,
          width: 0.75,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Checkbox(
            value: selected,
            onChanged: enabled ? (v) => onChanged(v ?? false) : null,
          ),
          const SizedBox(width: 4),
          Expanded(child: child),
        ],
      ),
    );
  }
}

class _PlanTag extends StatelessWidget {
  const _PlanTag({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.11),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        label,
        style: AppTypography.uiStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

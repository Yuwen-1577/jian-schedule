import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../../models/workspace/workspace_models.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../utils/constants.dart';
import '../course_edit_page.dart';

/// DDL 作业与考试倒计时的极简新增/编辑面板（窄屏 BottomSheet，宽屏居中 Dialog）。
class TaskEventEditorSheet extends StatefulWidget {
  const TaskEventEditorSheet({
    super.key,
    required this.semesterId,
    required this.subjects,
    this.initialSubjectId,
    this.existing,
    this.onSave,
  });

  final String semesterId;
  final List<Subject> subjects;
  final String? initialSubjectId;
  final TaskEvent? existing;

  /// 若提供 `onSave`，将在关闭编辑面板前先完成持久化，失败时保留用户草稿不丢失（P2-4.2）。
  final Future<void> Function(TaskEvent event)? onSave;

  static Future<TaskEvent?> show(
    BuildContext context, {
    required String semesterId,
    required List<Subject> subjects,
    String? initialSubjectId,
    TaskEvent? existing,
    Future<void> Function(TaskEvent event)? onSave,
  }) {
    final wide = isDesktopSize(MediaQuery.sizeOf(context));
    final editor = TaskEventEditorSheet(
      semesterId: semesterId,
      subjects: subjects,
      initialSubjectId: initialSubjectId,
      existing: existing,
      onSave: onSave,
    );
    if (wide) {
      return showDialog<TaskEvent>(
        context: context,
        builder: (_) => Dialog(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: editor,
          ),
        ),
      );
    }
    return showModalBottomSheet<TaskEvent>(
      context: context,
      isScrollControlled: true,
      builder: (sheetCtx) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(sheetCtx).bottom,
        ),
        child: SafeArea(top: false, child: editor),
      ),
    );
  }

  @override
  State<TaskEventEditorSheet> createState() => _TaskEventEditorSheetState();
}

class _TaskEventEditorSheetState extends State<TaskEventEditorSheet> {
  static const _reminderPresets = <({int minutes, String label})>[
    (minutes: 0, label: '不提醒'),
    (minutes: 15, label: '提前 15 分钟'),
    (minutes: 60, label: '提前 1 小时'),
    (minutes: 180, label: '提前 3 小时'),
    (minutes: 1440, label: '提前 1 天'),
  ];

  static String _formatReminderMinutes(int minutes) {
    if (minutes <= 0) return '不提醒';
    if (minutes % 1440 == 0) return '提前 ${minutes ~/ 1440} 天';
    if (minutes % 60 == 0) return '提前 ${minutes ~/ 60} 小时';
    return '提前 $minutes 分钟';
  }

  late final TextEditingController _titleController;
  late final TextEditingController _locationController;
  late final TextEditingController _noteController;

  late TaskEventKind _kind;
  late DateTime _dueAt;
  late int _reminderMinutesBefore;
  int? _customReminderMinutes;
  String? _subjectId;
  String? _titleError;
  String? _saveError;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _titleController = TextEditingController(text: existing?.title ?? '');
    _locationController = TextEditingController(text: existing?.location ?? '');
    _noteController = TextEditingController(text: existing?.note ?? '');
    _kind = existing?.kind ?? TaskEventKind.ddl;
    _subjectId = existing?.subjectId ?? widget.initialSubjectId;
    _reminderMinutesBefore = existing?.reminderMinutesBefore ?? 60;
    if (existing != null &&
        !_reminderPresets.any((p) => p.minutes == _reminderMinutesBefore)) {
      _customReminderMinutes = _reminderMinutesBefore;
    }

    final now = DateTime.now();
    _dueAt = existing?.dueAt ??
        DateTime(now.year, now.month, now.day, 23, 59)
            .add(const Duration(days: 1));
  }

  @override
  void dispose() {
    _titleController.dispose();
    _locationController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  Future<void> _pickDateTime() async {
    final date = await showDatePicker(
      context: context,
      initialDate: _dueAt,
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
    );
    if (date == null || !mounted) return;

    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_dueAt),
    );
    if (!mounted) return;
    final t = time ?? TimeOfDay.fromDateTime(_dueAt);
    setState(() {
      _dueAt = DateTime(date.year, date.month, date.day, t.hour, t.minute);
    });
  }

  void _applyQuickOffset(int days, {int hour = 23, int minute = 59}) {
    final now = DateTime.now();
    final target = DateTime(now.year, now.month, now.day, hour, minute)
        .add(Duration(days: days));
    setState(() => _dueAt = target);
  }

  Future<void> _submit() async {
    if (_saving) return;
    final title = _titleController.text.trim();
    if (title.isEmpty) {
      setState(() => _titleError = '请输入标题');
      return;
    }
    final existing = widget.existing;
    final location = _kind == TaskEventKind.exam
        ? _locationController.text.trim()
        : '';
    final event = existing != null
        ? existing.copyWith(
            subjectId: _subjectId,
            clearSubject: _subjectId == null,
            kind: _kind,
            title: title,
            dueAt: _dueAt,
            location: location,
            note: _noteController.text.trim(),
            reminderMinutesBefore: _reminderMinutesBefore,
          )
        : TaskEvent(
            semesterId: widget.semesterId,
            subjectId: _subjectId,
            kind: _kind,
            title: title,
            dueAt: _dueAt,
            location: location,
            note: _noteController.text.trim(),
            reminderMinutesBefore: _reminderMinutesBefore,
          );
    if (widget.onSave != null) {
      setState(() {
        _saving = true;
        _saveError = null;
      });
      try {
        await widget.onSave!(event);
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _saving = false;
          _saveError = '保存失败，草稿已保留：$e';
        });
        return;
      }
      if (!mounted) return;
      if (event.reminderMinutesBefore > 0) {
        await promptAndroidReminderPermissionIfNeeded(
          context,
          featureLabel: event.kind == TaskEventKind.exam ? '考试' : 'DDL 任务',
        );
        if (!mounted) return;
      }
    }
    Navigator.of(context).pop(event);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final dueLabel =
        '${DateFormat('M月d日').format(_dueAt)} ${weekdayNames[_dueAt.weekday - 1]} ${DateFormat('HH:mm').format(_dueAt)}';

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.enter, control: true): _submit,
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (!_saving) Navigator.of(context).pop();
        },
      },
      child: SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(Gap.xl, Gap.lg, Gap.xl, Gap.xl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                widget.existing == null ? '新建日程任务' : '编辑任务',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              IconButton(
                onPressed: _saving ? null : () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close, size: 20),
                tooltip: '关闭',
              ),
            ],
          ),
          const SizedBox(height: Gap.md),

          // 类型切换：DDL vs 考试
          SegmentedButton<TaskEventKind>(
            segments: const [
              ButtonSegment(
                value: TaskEventKind.ddl,
                icon: Icon(Icons.check_circle_outline, size: 17),
                label: Text('作业 DDL'),
              ),
              ButtonSegment(
                value: TaskEventKind.exam,
                icon: Icon(Icons.event_note_outlined, size: 17),
                label: Text('考试倒计时'),
              ),
            ],
            selected: {_kind},
            onSelectionChanged: (v) => setState(() => _kind = v.first),
          ),
          const SizedBox(height: Gap.lg),

          TextField(
            controller: _titleController,
            autofocus: widget.existing == null,
            decoration: InputDecoration(
              labelText: _kind == TaskEventKind.exam ? '考试名称 *' : '任务标题 *',
              hintText: _kind == TaskEventKind.exam
                  ? '例如：数据结构期末考试'
                  : '例如：提交第 4 次实验报告',
              errorText: _titleError,
            ),
            onChanged: (_) {
              if (_titleError != null) setState(() => _titleError = null);
            },
          ),
          const SizedBox(height: Gap.md),

          // 截止时间 + 快捷胶囊
          MergeSemantics(
            child: Semantics(
              button: true,
              hint: '点击选择日期与时间',
              child: InkWell(
                onTap: _pickDateTime,
                borderRadius: BorderRadius.circular(AppRadius.sm),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Gap.lg,
                    vertical: Gap.md,
                  ),
                  decoration: BoxDecoration(
                    color: ws.cardBg,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(color: ws.subtleBorder),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.schedule_outlined,
                        size: 18,
                        color: _kind == TaskEventKind.exam
                            ? ws.exam
                            : cs.primary,
                      ),
                      const SizedBox(width: Gap.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _kind == TaskEventKind.exam ? '考试时间' : '截止时间',
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              dueLabel,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w500,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(Icons.chevron_right, color: cs.onSurfaceVariant),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: Gap.sm),
          Wrap(
            spacing: Gap.sm,
            runSpacing: Gap.xs,
            children: [
              ActionChip(
                label: const Text('今晚 23:59'),
                onPressed: () => _applyQuickOffset(0),
              ),
              ActionChip(
                label: const Text('明天'),
                onPressed: () => _applyQuickOffset(1),
              ),
              ActionChip(
                label: const Text('3 天后'),
                onPressed: () => _applyQuickOffset(3),
              ),
              ActionChip(
                label: const Text('下周'),
                onPressed: () => _applyQuickOffset(7, hour: 9, minute: 0),
              ),
            ],
          ),

          const SizedBox(height: Gap.md),
          Row(
            children: [
              Icon(
                _reminderMinutesBefore == 0
                    ? Icons.notifications_off_outlined
                    : Icons.notifications_active_outlined,
                size: 16,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                '提前提醒',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: Gap.xs),
          Wrap(
            spacing: Gap.sm,
            runSpacing: Gap.xs,
            children: [
              for (final preset in _reminderPresets)
                ChoiceChip(
                  label: Text(preset.label),
                  selected: _reminderMinutesBefore == preset.minutes,
                  onSelected: _saving
                      ? null
                      : (selected) {
                          if (selected) {
                            setState(
                              () => _reminderMinutesBefore = preset.minutes,
                            );
                          }
                        },
                ),
              if (_customReminderMinutes != null)
                ChoiceChip(
                  label: Text(_formatReminderMinutes(_customReminderMinutes!)),
                  selected: _reminderMinutesBefore == _customReminderMinutes,
                  onSelected: _saving
                      ? null
                      : (selected) {
                          if (selected) {
                            setState(
                              () => _reminderMinutesBefore =
                                  _customReminderMinutes!,
                            );
                          }
                        },
                ),
            ],
          ),

          if (widget.subjects.isNotEmpty) ...[
            const SizedBox(height: Gap.md),
            DropdownButtonFormField<String?>(
              initialValue: widget.subjects.any((s) => s.id == _subjectId)
                  ? _subjectId
                  : null,
              decoration: const InputDecoration(labelText: '关联课程（可选）'),
              items: [
                const DropdownMenuItem<String?>(
                  value: null,
                  child: Text('不关联特定课程（通用事项）'),
                ),
                for (final subject in widget.subjects)
                  DropdownMenuItem<String?>(
                    value: subject.id,
                    child: Text(subject.name, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (v) => setState(() => _subjectId = v),
            ),
          ],

          if (_kind == TaskEventKind.exam) ...[
            const SizedBox(height: Gap.md),
            TextField(
              controller: _locationController,
              decoration: const InputDecoration(
                labelText: '考场地点（可选）',
                hintText: '例如：厚德楼 A202 · 座位 18',
              ),
            ),
          ],

          const SizedBox(height: Gap.md),
          TextField(
            controller: _noteController,
            maxLines: 2,
            decoration: const InputDecoration(
              labelText: '补充说明（可选）',
              hintText: '范围、携带物品或提交链接备注',
            ),
          ),
          if (_saveError != null) ...[
            const SizedBox(height: Gap.md),
            Semantics(
              liveRegion: true,
              child: Text(
                _saveError!,
                style: TextStyle(fontSize: 12.5, color: cs.error),
              ),
            ),
          ],
          const SizedBox(height: Gap.xl),

          FilledButton(
            onPressed: _saving ? null : _submit,
            child: Text(
              _saving
                  ? '保存中…'
                  : (widget.existing == null ? '保存任务' : '更新任务'),
            ),
          ),
        ],
      ),
      ),
    );
  }
}

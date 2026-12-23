import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/schedule_set.dart';
import '../providers/schedule_provider.dart';
import '../utils/constants.dart';
import '../widgets/app_toast.dart';

class ScheduleSetManagePage extends StatefulWidget {
  const ScheduleSetManagePage({super.key});

  @override
  State<ScheduleSetManagePage> createState() => _ScheduleSetManagePageState();
}

class _ScheduleSetManagePageState extends State<ScheduleSetManagePage> {
  static const List<int> _presetMaxWeeks = [16, 18, 20, 25];

  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final provider = context.watch<ScheduleProvider>();
    final sets = provider.scheduleSets;

    return Scaffold(
      appBar: AppBar(title: const Text('学期管理')),
      body: ListView.separated(
        padding: const EdgeInsets.all(16),
        itemCount: sets.length,
        separatorBuilder: (_, _) => const SizedBox(height: 10),
        itemBuilder: (context, index) {
          final set = sets[index];
          final isActive = set.id == provider.activeSetId;
          return Card(
            child: ListTile(
              leading: isActive
                  ? Icon(Icons.check_circle, color: cs.primary)
                  : const Icon(Icons.schedule),
              title: Text(
                set.name,
                style: TextStyle(
                  fontWeight: isActive ? FontWeight.bold : FontWeight.normal,
                ),
              ),
              subtitle: Text(
                '${set.semesterStart.year}年${set.semesterStart.month}月${set.semesterStart.day}日开始 · 共 ${set.maxWeeks} 周',
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: '编辑学期',
                    icon: const Icon(Icons.edit, size: 20),
                    onPressed: _busy ? null : () => _editSet(provider, set),
                  ),
                  if (sets.length > 1)
                    IconButton(
                      tooltip: '删除学期',
                      icon: Icon(
                        Icons.delete_outline,
                        size: 20,
                        color: cs.error,
                      ),
                      onPressed: _busy ? null : () => _deleteSet(provider, set),
                    ),
                ],
              ),
              onTap: (isActive || _busy)
                  ? null
                  : () => provider.switchSet(set.id),
            ),
          );
        },
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _busy ? null : () => _createSet(provider),
        tooltip: '新建学期',
        child: const Icon(Icons.add),
      ),
    );
  }

  List<int> _weekOptionsFor(int currentWeeks) {
    final set = <int>{..._presetMaxWeeks, currentWeeks};
    return set.toList()..sort();
  }

  Future<void> _createSet(ScheduleProvider provider) async {
    final result = await showDialog<
      ({String name, DateTime semesterStart, int maxWeeks})
    >(
      context: context,
      builder: (_) => _SemesterFormDialog(
        title: '新建学期',
        confirmLabel: '创建',
        initialName: '新学期 ${provider.scheduleSets.length + 1}',
        initialMonday: defaultSemesterStart,
        initialMaxWeeks: 20,
        weekOptions: _presetMaxWeeks,
        canEditDatesAndWeeks: true,
      ),
    );

    if (result == null || result.name.isEmpty || !mounted) return;
    setState(() => _busy = true);
    try {
      final newSet = await provider.createSet(
        result.name,
        maxWeeks: result.maxWeeks,
      );
      await provider.switchSet(newSet.id);
      if (result.semesterStart != normalizeSemesterStart(newSet.semesterStart)) {
        await provider.setSemesterStart(result.semesterStart);
      }
      if (mounted) AppToast.show(context, '已创建并切换至「${result.name}」');
    } catch (e) {
      if (mounted) AppToast.show(context, '创建失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editSet(ScheduleProvider provider, ScheduleSet set) async {
    final isActive = set.id == provider.activeSetId;
    final result = await showDialog<
      ({String name, DateTime semesterStart, int maxWeeks})
    >(
      context: context,
      builder: (_) => _SemesterFormDialog(
        title: '编辑学期',
        confirmLabel: '确定',
        initialName: set.name,
        initialMonday: normalizeSemesterStart(set.semesterStart),
        initialMaxWeeks: set.maxWeeks,
        weekOptions: _weekOptionsFor(set.maxWeeks),
        canEditDatesAndWeeks: isActive,
      ),
    );

    if (result == null || result.name.isEmpty || !mounted) return;
    setState(() => _busy = true);
    try {
      if (result.name != set.name) {
        await provider.renameSet(set.id, result.name);
      }
      if (isActive) {
        if (result.semesterStart != normalizeSemesterStart(set.semesterStart)) {
          await provider.setSemesterStart(result.semesterStart);
        }
        if (result.maxWeeks != set.maxWeeks) {
          await provider.setMaxWeeks(result.maxWeeks);
        }
      }
      if (mounted) AppToast.show(context, '已更新学期「${result.name}」');
    } catch (e) {
      if (mounted) AppToast.show(context, '更新失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteSet(ScheduleProvider provider, ScheduleSet set) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除学期'),
        content: Text('确定删除「${set.name}」？该学期下的所有课程也会被删除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await provider.deleteSet(set.id);
      if (mounted) AppToast.show(context, '已删除「${set.name}」');
    } catch (e) {
      if (mounted) AppToast.show(context, '删除失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}

class _SemesterFormDialog extends StatefulWidget {
  const _SemesterFormDialog({
    required this.title,
    required this.confirmLabel,
    required this.initialName,
    required this.initialMonday,
    required this.initialMaxWeeks,
    required this.weekOptions,
    required this.canEditDatesAndWeeks,
  });

  final String title;
  final String confirmLabel;
  final String initialName;
  final DateTime initialMonday;
  final int initialMaxWeeks;
  final List<int> weekOptions;
  final bool canEditDatesAndWeeks;

  @override
  State<_SemesterFormDialog> createState() => _SemesterFormDialogState();
}

class _SemesterFormDialogState extends State<_SemesterFormDialog> {
  late final TextEditingController _nameCtrl;
  late DateTime _selectedMonday;
  late int _selectedMaxWeeks;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.initialName);
    _selectedMonday = widget.initialMonday;
    _selectedMaxWeeks = widget.initialMaxWeeks;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(widget.title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _nameCtrl,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '学期名称',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              '第一教学周周一',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            OutlinedButton.icon(
              onPressed: !widget.canEditDatesAndWeeks
                  ? null
                  : () async {
                      final picked = await showDatePicker(
                        context: context,
                        initialDate: _selectedMonday,
                        firstDate: DateTime(2020),
                        lastDate: DateTime(2035),
                      );
                      if (picked != null && mounted) {
                        setState(() {
                          _selectedMonday = normalizeSemesterStart(picked);
                        });
                      }
                    },
              icon: const Icon(Icons.calendar_today_outlined, size: 16),
              label: Text(
                '${_selectedMonday.year}年${_selectedMonday.month}月${_selectedMonday.day}日（周一）',
              ),
            ),
            const SizedBox(height: 14),
            Text(
              '本学期总周数',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final weeks in widget.weekOptions)
                  ChoiceChip(
                    label: Text('$weeks 周'),
                    selected: _selectedMaxWeeks == weeks,
                    onSelected: !widget.canEditDatesAndWeeks
                        ? null
                        : (_) => setState(() => _selectedMaxWeeks = weeks),
                  ),
              ],
            ),
            if (!widget.canEditDatesAndWeeks) ...[
              const SizedBox(height: 8),
              Text(
                '切换为当前学期后可修改开学日期与总周数',
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            final trimmed = _nameCtrl.text.trim();
            if (trimmed.isEmpty) return;
            Navigator.pop(context, (
              name: trimmed,
              semesterStart: _selectedMonday,
              maxWeeks: _selectedMaxWeeks,
            ));
          },
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/schedule_set.dart';
import '../providers/schedule_provider.dart';
import '../widgets/app_toast.dart';

class ScheduleSetManagePage extends StatefulWidget {
  const ScheduleSetManagePage({super.key});

  @override
  State<ScheduleSetManagePage> createState() => _ScheduleSetManagePageState();
}

class _ScheduleSetManagePageState extends State<ScheduleSetManagePage> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final provider = context.watch<ScheduleProvider>();
    final sets = provider.scheduleSets;

    return Scaffold(
      appBar: AppBar(title: const Text('管理课表集')),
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
                '${set.semesterStart.year}年${set.semesterStart.month}月${set.semesterStart.day}日开始',
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: '重命名',
                    icon: const Icon(Icons.edit, size: 20),
                    onPressed: _busy ? null : () => _renameSet(provider, set),
                  ),
                  if (sets.length > 1)
                    IconButton(
                      tooltip: '删除',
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
        tooltip: '新建课表集',
        child: const Icon(Icons.add),
      ),
    );
  }

  Future<void> _createSet(ScheduleProvider provider) async {
    final ctrl = TextEditingController(
      text: '未命名课表集${provider.scheduleSets.length + 1}',
    );
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建课表集'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: '课表集名称',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('创建'),
          ),
        ],
      ),
    ).whenComplete(ctrl.dispose);

    if (result == null || result.isEmpty || !mounted) return;
    setState(() => _busy = true);
    try {
      final newSet = await provider.createSet(result);
      await provider.switchSet(newSet.id);
      if (mounted) AppToast.show(context, '已创建并切换至「$result」');
    } catch (e) {
      if (mounted) AppToast.show(context, '创建失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _renameSet(ScheduleProvider provider, ScheduleSet set) async {
    final ctrl = TextEditingController(text: set.name);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名课表集'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: '课表集名称',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    ).whenComplete(ctrl.dispose);

    if (result == null || result.isEmpty || !mounted) return;
    setState(() => _busy = true);
    try {
      await provider.renameSet(set.id, result);
      if (mounted) AppToast.show(context, '已重命名为「$result」');
    } catch (e) {
      if (mounted) AppToast.show(context, '重命名失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteSet(ScheduleProvider provider, ScheduleSet set) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除课表集'),
        content: Text('确定删除「${set.name}」？该课表集下的所有课程也会被删除。'),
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

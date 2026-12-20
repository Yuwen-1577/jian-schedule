import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/workspace/workspace_models.dart';
import '../../providers/schedule_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../utils/constants.dart';
import '../../widgets/app_toast.dart';

/// 课程实体编辑 / 删除面板（改名、改授课教师、换色、修改备注或删除课程空间）。
class SubjectEditDialog extends StatefulWidget {
  const SubjectEditDialog({super.key, required this.subject});

  final Subject subject;

  static Future<bool?> show(
    BuildContext context, {
    required Subject subject,
  }) {
    final wide = isDesktopSize(MediaQuery.sizeOf(context));
    final child = SubjectEditDialog(subject: subject);
    if (wide) {
      return showDialog<bool>(
        context: context,
        builder: (_) => Dialog(
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: child,
          ),
        ),
      );
    }
    return showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (sheetCtx) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(sheetCtx).bottom,
        ),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(child: child),
        ),
      ),
    );
  }

  /// 直接弹出删除确认对话框并执行级联软删除（同时刷新课表投影）。
  static Future<bool> confirmDelete(
    BuildContext context,
    Subject subject,
  ) async {
    final cs = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除「${subject.name}」课程空间？'),
        content: const Text(
          '将同时软删除该课程下的排课、速记与题库，关联的 DDL 作业会保留为通用事项。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: cs.error),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return false;

    final ws = context.read<WorkspaceProvider>();
    final schedule = context.read<ScheduleProvider>();
    await ws.deleteSubject(subject.id);
    await schedule.loadData();
    if (context.mounted) {
      AppToast.show(context, '已删除课程「${subject.name}」');
    }
    return true;
  }

  @override
  State<SubjectEditDialog> createState() => _SubjectEditDialogState();
}

class _SubjectEditDialogState extends State<SubjectEditDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _teacherCtrl;
  late final TextEditingController _noteCtrl;
  late int _colorValue;
  bool _saving = false;
  String? _nameError;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.subject.name);
    _teacherCtrl = TextEditingController(text: widget.subject.teacher);
    _noteCtrl = TextEditingController(text: widget.subject.note);
    _colorValue = widget.subject.colorValue;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _teacherCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _nameError = '课程名称不能为空');
      return;
    }
    final nav = Navigator.of(context);
    final rootContext = nav.context;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    setState(() => _saving = true);
    try {
      final ws = context.read<WorkspaceProvider>();
      final schedule = context.read<ScheduleProvider>();
      final updated = widget.subject.copyWith(
        name: name,
        teacher: _teacherCtrl.text.trim(),
        colorValue: _colorValue,
        note: _noteCtrl.text.trim(),
      );
      await ws.updateSubject(updated);
      await schedule.loadData();
      if (!mounted) return;
      nav.pop(true);
      if (rootContext.mounted) {
        AppToast.show(rootContext, '已更新课程信息', overlay: overlay);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      AppToast.show(context, '更新课程失败：$e', isError: true);
    }
  }

  Future<void> _deleteFromDialog() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final deleted = await SubjectEditDialog.confirmDelete(
        context,
        widget.subject,
      );
      if (!mounted) return;
      if (deleted) {
        Navigator.of(context).pop(true);
      } else {
        setState(() => _saving = false);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      AppToast.show(context, '删除课程失败：$e', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);

    return Container(
      color: ws.cardBg,
      padding: const EdgeInsets.fromLTRB(22, 18, 22, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: intToColor(_colorValue),
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 9),
              const Expanded(
                child: Text(
                  '编辑课程信息',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(
                tooltip: '关闭',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 18),
                onPressed: _saving ? null : () => Navigator.of(context).pop(),
              ),
            ],
          ),
          const SizedBox(height: 16),

          TextField(
            controller: _nameCtrl,
            decoration: InputDecoration(
              labelText: '课程名称 *',
              isDense: true,
              errorText: _nameError,
            ),
            onChanged: (_) {
              if (_nameError != null) setState(() => _nameError = null);
            },
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _teacherCtrl,
            decoration: const InputDecoration(
              labelText: '授课教师',
              hintText: '可选',
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _noteCtrl,
            maxLines: 3,
            decoration: const InputDecoration(
              labelText: '课程备注',
              hintText: '考核方式、参考教材或成绩占比等',
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: 14),

          Text(
            '课程配色',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final c in presetColors)
                InkWell(
                  onTap: () => setState(() => _colorValue = c),
                  customBorder: const CircleBorder(),
                  child: Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: intToColor(c),
                      shape: BoxShape.circle,
                      border: _colorValue == c
                          ? Border.all(color: cs.onSurface, width: 2)
                          : Border.all(color: ws.subtleBorder, width: 0.75),
                    ),
                    child: _colorValue == c
                        ? Icon(
                            Icons.check,
                            size: 13,
                            color: isDarkColor(c)
                                ? Colors.white
                                : Colors.black87,
                          )
                        : null,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 20),

          Row(
            children: [
              TextButton.icon(
                onPressed: _saving ? null : _deleteFromDialog,
                style: TextButton.styleFrom(foregroundColor: cs.error),
                icon: const Icon(Icons.delete_outline, size: 16),
                label: const Text('删除课程'),
              ),
              const Spacer(),
              OutlinedButton(
                onPressed: _saving ? null : () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _saving ? null : _save,
                child: Text(_saving ? '保存中…' : '保存更改'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/workspace/workspace_models.dart';
import '../providers/workspace_provider.dart';
import '../theme/app_theme.dart';
import '../utils/constants.dart';
import 'app_toast.dart';

/// 共享的新建课程空间弹窗（统一 HomePage 侧栏与 SubjectsHubPage，避免重复代码与控制器过早 dispose）。
class CreateSubjectDialog {
  CreateSubjectDialog._();

  static const List<String> _swatchNames = [
    '晨雾灰蓝',
    '橄榄苔绿',
    '陶土暖橙',
    '焦糖琥珀',
    '丁香淡紫',
    '海盐青灰',
    '玫瑰尘粉',
    '燕麦暖棕',
  ];

  static Future<Subject?> show(BuildContext context) async {
    final nameCtrl = TextEditingController();
    final teacherCtrl = TextEditingController();
    int selectedColor = presetColors.first;
    bool saving = false;
    String? nameError;

    final created = await showDialog<Subject>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final cs = Theme.of(ctx).colorScheme;
          Future<void> submit() async {
            if (saving) return;
            final trimmedName = nameCtrl.text.trim();
            if (trimmedName.isEmpty) {
              setDialogState(() => nameError = '请输入课程名称');
              return;
            }
            setDialogState(() {
              saving = true;
              nameError = null;
            });
            try {
              final subject = await ctx.read<WorkspaceProvider>().createSubject(
                name: trimmedName,
                teacher: teacherCtrl.text.trim(),
                colorValue: selectedColor,
              );
              if (ctx.mounted) Navigator.pop(ctx, subject);
            } catch (e) {
              if (ctx.mounted) {
                setDialogState(() => saving = false);
                AppToast.show(ctx, '创建课程失败：$e', isError: true);
              }
            }
          }

          return AlertDialog(
            title: const Text('新建课程空间'),
            content: SingleChildScrollView(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: nameCtrl,
                      autofocus: true,
                      enabled: !saving,
                      textInputAction: TextInputAction.next,
                      onChanged: (_) {
                        if (nameError != null) {
                          setDialogState(() => nameError = null);
                        }
                      },
                      decoration: InputDecoration(
                        labelText: '课程名称 *',
                        hintText: '例如：中国近现代史纲要',
                        errorText: nameError,
                      ),
                    ),
                    const SizedBox(height: Gap.md),
                    TextField(
                      controller: teacherCtrl,
                      enabled: !saving,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => submit(),
                      decoration: const InputDecoration(labelText: '授课教师（可选）'),
                    ),
                    const SizedBox(height: Gap.md),
                    Text(
                      '课程标识色',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: Gap.xs),
                    Wrap(
                      spacing: 4,
                      runSpacing: 4,
                      children: [
                        for (int i = 0; i < 8 && i < presetColors.length; i++)
                          Builder(
                            builder: (_) {
                              final c = presetColors[i];
                              final selected = selectedColor == c;
                              final swatchColor = intToColor(c);
                              final checkColor =
                                  swatchColor.computeLuminance() > 0.35
                                  ? const Color(0xFF1C1B18)
                                  : Colors.white;
                              return Semantics(
                                button: true,
                                selected: selected,
                                label: _swatchNames[i],
                                child: InkWell(
                                  onTap: saving
                                      ? null
                                      : () => setDialogState(
                                          () => selectedColor = c,
                                        ),
                                  customBorder: const CircleBorder(),
                                  child: SizedBox(
                                    width: 44,
                                    height: 44,
                                    child: Center(
                                      child: Container(
                                        width: 28,
                                        height: 28,
                                        decoration: BoxDecoration(
                                          color: swatchColor,
                                          shape: BoxShape.circle,
                                          border: selected
                                              ? Border.all(
                                                  color: cs.onSurface,
                                                  width: 2,
                                                )
                                              : Border.all(
                                                  color: cs.outlineVariant,
                                                  width: 0.75,
                                                ),
                                        ),
                                        child: selected
                                            ? Icon(
                                                Icons.check_rounded,
                                                size: 16,
                                                color: checkColor,
                                              )
                                            : null,
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: saving ? null : () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: saving ? null : submit,
                child: Text(saving ? '创建中…' : '创建'),
              ),
            ],
          );
        },
      ),
    ).whenComplete(() {
      nameCtrl.dispose();
      teacherCtrl.dispose();
    });

    return created;
  }
}

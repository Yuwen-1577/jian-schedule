import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../providers/schedule_provider.dart';
import '../widgets/app_toast.dart';
import 'wakeup_bin_parser.dart';

/// WakeUp `.bin` 课表导入交互助手。
///
/// 采用「新建独立学期并自动切换」策略，绝不覆盖用户已有的其他学期、笔记和题库。
class WakeupBinImportHelper {
  static Future<void> importFromWakeupBin(
    BuildContext context,
    ScheduleProvider provider,
  ) async {
    try {
      // Android SAF 上 FileType.custom(['bin']) 容易被部分文件管理器置灰，
      // 因此仅在桌面端按 .bin 过滤，Android 保持放开并在读取后严格校验 JSON 行结构。
      final isAndroid = !kIsWeb && Platform.isAndroid;
      final picked = await FilePicker.platform.pickFiles(
        type: isAndroid ? FileType.any : FileType.custom,
        allowedExtensions: isAndroid ? null : const ['bin'],
      );
      if (picked == null || picked.files.isEmpty) return;

      final filePath = picked.files.first.path;
      if (filePath == null) return;

      final result = await WakeupBinParser.parseFile(filePath);
      if (!context.mounted) return;

      final confirmed = await _showPreviewDialog(context, result);
      if (confirmed != true || !context.mounted) return;

      final semester = await provider.importWakeupBin(result);
      if (!context.mounted) return;

      AppToast.show(
        context,
        '已新建学期「${semester.name}」：${result.subjects.length} 门课程，'
        '${result.slots.length} 条排课',
      );
    } on WakeupBinParseException catch (e) {
      if (!context.mounted) return;
      _showError(context, '解析失败：${e.message}');
    } catch (e) {
      if (!context.mounted) return;
      _showError(context, '导入失败：$e');
    }
  }

  static Future<bool?> _showPreviewDialog(
    BuildContext context,
    WakeupBinImportResult result,
  ) {
    final start = result.semester.semesterStart;
    final startStr =
        '${start.year}-${start.month.toString().padLeft(2, '0')}-${start.day.toString().padLeft(2, '0')}';

    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('导入 WakeUp 课表'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('新学期名称：${result.semester.name}'),
              const SizedBox(height: 4),
              Text('开学日期：$startStr（周一）'),
              Text(
                '课程数：${result.subjects.length} 门（${result.slots.length} 条排课）',
              ),
              Text('时间段：第 1–${result.timeSlots.length} 节'),
              if (result.subjects.isNotEmpty) ...[
                const SizedBox(height: 12),
                const Text(
                  '课程预览：',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 4),
                for (final subject in result.subjects.take(6))
                  Padding(
                    padding: const EdgeInsets.only(left: 8, top: 2),
                    child: Text('• ${subject.name}'),
                  ),
                if (result.subjects.length > 6)
                  Padding(
                    padding: const EdgeInsets.only(left: 8, top: 2),
                    child: Text(
                      '… 等共 ${result.subjects.length} 门课程',
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
              if (result.warnings.isNotEmpty) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.orange.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final warning in result.warnings)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            '• $warning',
                            style: TextStyle(
                              fontSize: 12,
                              color: Colors.orange[900],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Text(
                '说明：将以独立新学期导入并自动切换，不会覆盖已有学期数据。',
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('导入新学期'),
          ),
        ],
      ),
    );
  }

  static void _showError(BuildContext context, String message) {
    AppToast.show(context, message, isError: true);
  }
}

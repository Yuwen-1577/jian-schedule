import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/workspace_provider.dart';
import '../theme/app_theme.dart';
import '../utils/constants.dart';
import '../utils/provider_extensions.dart';
import '../widgets/app_toast.dart';
import 'tabular_schedule_import_service.dart';

/// 离线 `.xlsx` / `.csv` 课表导入交互助手（零网络依赖、零 AI 额度消耗，解析运行于后台 Isolate）。
class TabularScheduleImportHelper {
  TabularScheduleImportHelper._();

  static Future<void> importFromFile(
    BuildContext context,
    ScheduleProvider scheduleProvider, {
    WorkspaceProvider? workspaceProvider,
  }) async {
    try {
      final isAndroid = !kIsWeb && Platform.isAndroid;
      final picked = await FilePicker.platform.pickFiles(
        type: isAndroid ? FileType.any : FileType.custom,
        allowedExtensions: isAndroid ? null : const ['xlsx', 'csv', 'tsv'],
        withData: kIsWeb,
      );
      if (picked == null || picked.files.isEmpty) return;

      final file = picked.files.first;
      final name = file.name.trim();
      final lower = name.toLowerCase();
      if (!lower.endsWith('.xlsx') &&
          !lower.endsWith('.csv') &&
          !lower.endsWith('.tsv') &&
          !lower.endsWith('.xls')) {
        if (!context.mounted) return;
        AppToast.show(context, '请选择 .xlsx 或 .csv 格式的课表文件', isError: true);
        return;
      }

      final Uint8List bytes;
      if (file.path != null) {
        final f = File(file.path!);
        if (!await f.exists()) {
          throw const TabularScheduleParseException('找不到所选表格文件');
        }
        final len = await f.length();
        if (len == 0) {
          throw const TabularScheduleParseException('所选表格文件为空');
        }
        if (len > TabularScheduleImportService.maxFileBytes) {
          throw const TabularScheduleParseException('文件过大（最大支持 10 MB）');
        }
        bytes = await f.readAsBytes();
      } else if (file.bytes != null) {
        if (file.bytes!.isEmpty) {
          throw const TabularScheduleParseException('所选表格文件为空');
        }
        if (file.bytes!.length > TabularScheduleImportService.maxFileBytes) {
          throw const TabularScheduleParseException('文件过大（最大支持 10 MB）');
        }
        bytes = file.bytes!;
      } else {
        return;
      }

      final setId = scheduleProvider.activeSetId;
      final maxWeeks =
          scheduleProvider.maxWeeks.clamp(1, maxAllowedSemesterWeeks);
      final maxPeriods = scheduleProvider.timeSlots.isNotEmpty
          ? scheduleProvider.timeSlots.length
          : 12;

      final result = await Isolate.run(
        () => TabularScheduleImportService.parseBytesAuto(
          bytes: bytes,
          fileName: name,
          scheduleSetId: setId,
          maxWeeks: maxWeeks,
          maxPeriods: maxPeriods,
        ),
      );

      if (!context.mounted) return;
      await presentAndCommitResult(
        context,
        result,
        scheduleProvider,
        workspaceProvider: workspaceProvider,
      );
    } on TabularScheduleParseException catch (e) {
      if (!context.mounted) return;
      AppToast.show(context, '解析失败：${e.message}', isError: true);
    } catch (e) {
      if (!context.mounted) return;
      AppToast.show(context, '导入失败：$e', isError: true);
    }
  }

  static Future<void> presentAndCommitResult(
    BuildContext context,
    TabularScheduleImportResult result,
    ScheduleProvider scheduleProvider, {
    WorkspaceProvider? workspaceProvider,
  }) async {
    if (result.isEmpty) {
      await _showEmptyDialog(context, result);
      return;
    }

    final semesterName = scheduleProvider.activeSet?.name ?? '当前课表';
    final confirmed = await _showPreviewDialog(
      context,
      result,
      semesterName: semesterName,
    );
    if (confirmed != true || !context.mounted) return;

    final resolvedWorkspace =
        workspaceProvider ?? context.tryRead<WorkspaceProvider>();
    final cloud = context.tryRead<CloudSyncProvider>();

    await scheduleProvider.addCourses(result.courses);
    await resolvedWorkspace?.refresh();
    await cloud?.refreshPendingDirtyCount();

    if (!context.mounted) return;
    AppToast.show(
      context,
      '已离线导入 ${result.courses.length} 条排课到「$semesterName」',
    );
  }

  static Future<void> _showEmptyDialog(
    BuildContext context,
    TabularScheduleImportResult result,
  ) {
    final ws = WorkspaceColors.of(context);
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('未识别到可导入的课程'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '支持两类表格格式：\n'
                '1. 按行清单表：含「课程名称、星期、节次（及可选周次/教室/教师）」表头；\n'
                '2. 二维周课表：含「周一～周五/周日」表头行与左侧节次列。',
                style: TextStyle(fontSize: 13, height: 1.5),
              ),
              if (result.warnings.isNotEmpty) ...[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: ws.examBg,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final w in result.warnings.take(6))
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            '• $w',
                            style: TextStyle(fontSize: 12, color: ws.exam),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  static Future<bool?> _showPreviewDialog(
    BuildContext context,
    TabularScheduleImportResult result, {
    required String semesterName,
  }) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final ws = WorkspaceColors.of(ctx);
        final formatLabel =
            result.detectedFormat == 'matrix' ? '二维星期×节次网格' : '按行课程清单';
        return AlertDialog(
          title: const Text('导入 Excel / CSV 课表'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (result.sourceName.isNotEmpty) ...[
                  Text('文件：${result.sourceName}'),
                  const SizedBox(height: 4),
                ],
                Text('识别结构：$formatLabel（离线本地解析）'),
                const SizedBox(height: 4),
                Text('导入至当前学期：$semesterName（共 ${result.courses.length} 条排课）'),
                const SizedBox(height: 12),
                const Text(
                  '课程预览：',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 4),
                for (final c in result.courses.take(7))
                  Padding(
                    padding: const EdgeInsets.only(left: 6, top: 2),
                    child: Text(
                      '• ${c.name}（${weekdayNames[(c.day - 1).clamp(0, 6)]} '
                      '第${c.startPeriod}-${c.endPeriod}节'
                      '${c.room.isNotEmpty ? ' · ${c.room}' : ''}）',
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                if (result.courses.length > 7)
                  Padding(
                    padding: const EdgeInsets.only(left: 6, top: 4),
                    child: Text(
                      '… 等共 ${result.courses.length} 条排课',
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                  ),
                if (result.warnings.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: ws.examBg,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final w in result.warnings.take(5))
                          Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Text(
                              '• $w',
                              style: TextStyle(fontSize: 12, color: ws.exam),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Text(
                  '说明：将追加导入到当前学期，不会覆盖或删除已有课程。',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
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
              child: const Text('确认导入'),
            ),
          ],
        );
      },
    );
  }
}

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/workspace_provider.dart';
import '../theme/app_theme.dart';
import '../utils/constants.dart';
import '../utils/provider_extensions.dart';
import '../widgets/app_toast.dart';
import 'ics_import_service.dart';

/// 标准日历 `.ics` 离线导入交互助手。
///
/// 采用「解析预览 + 确认后追加导入至当前学期」策略，不会覆盖或清空现有课程与日程。
class IcsImportHelper {
  IcsImportHelper._();

  static Future<void> importFromIcs(
    BuildContext context,
    ScheduleProvider scheduleProvider, {
    WorkspaceProvider? workspaceProvider,
  }) async {
    try {
      final isAndroid = !kIsWeb && Platform.isAndroid;
      final picked = await FilePicker.platform.pickFiles(
        type: isAndroid ? FileType.any : FileType.custom,
        allowedExtensions: isAndroid ? null : const ['ics'],
        withData: kIsWeb,
      );
      if (picked == null || picked.files.isEmpty) return;

      final pickedFile = picked.files.first;
      final String icsText;
      if (pickedFile.path != null) {
        icsText = await _readUtf8File(pickedFile.path!);
      } else if (pickedFile.bytes != null) {
        icsText = _decodeUtf8Bytes(pickedFile.bytes!);
      } else {
        return;
      }

      if (!context.mounted) return;
      await importFromContent(
        context,
        icsText,
        scheduleProvider,
        workspaceProvider: workspaceProvider,
      );
    } on IcsParseException catch (e) {
      if (!context.mounted) return;
      AppToast.show(context, '解析失败：${e.message}', isError: true);
    } catch (e) {
      if (!context.mounted) return;
      AppToast.show(context, '导入失败：$e', isError: true);
    }
  }

  /// 直接解析已读取的 `.ics` 文本并走预览确认与写入流程（亦便于测试复现）。
  static Future<void> importFromContent(
    BuildContext context,
    String icsText,
    ScheduleProvider scheduleProvider, {
    WorkspaceProvider? workspaceProvider,
  }) async {
    final semesterStart = scheduleProvider.semesterStart;
    final timeSlots = List.of(scheduleProvider.timeSlots);
    final activeSetId = scheduleProvider.activeSetId;
    final maxWeeks = scheduleProvider.maxWeeks;

    // IO-04：大文件（>= 32 KB）在后台 Isolate 中解析，避免 10 MB .ics 阻塞主线程 UI
    final result = icsText.length >= 32 * 1024
        ? await Isolate.run(
            () => IcsImportService.parseIcs(
              icsText,
              semesterStart: semesterStart,
              timeSlots: timeSlots,
              semesterId: activeSetId,
              scheduleSetId: activeSetId,
              maxWeeks: maxWeeks,
            ),
          )
        : IcsImportService.parseIcs(
            icsText,
            semesterStart: semesterStart,
            timeSlots: timeSlots,
            semesterId: activeSetId,
            scheduleSetId: activeSetId,
            maxWeeks: maxWeeks,
          );

    if (!context.mounted) return;
    if (result.isEmpty) {
      await _showEmptyResultDialog(context, result);
      return;
    }

    final resolvedWorkspace =
        workspaceProvider ?? context.tryRead<WorkspaceProvider>();
    final confirmed = await _showPreviewDialog(
      context,
      result,
      semesterName: scheduleProvider.activeSet?.name ?? '当前课表',
      canImportTasks: resolvedWorkspace != null,
    );
    if (confirmed != true || !context.mounted) return;

    final cloud = context.tryRead<CloudSyncProvider>();
    // IO-04：使用单事务批量写入全部课程，取代逐条 addCourse 导致的非原子半导入与多次全表刷新
    final importedCourses = result.courses.length;
    if (result.courses.isNotEmpty) {
      await scheduleProvider.addCourses(result.courses);
    }

    var importedTasks = 0;
    if (resolvedWorkspace != null) {
      for (final task in result.tasks) {
        await resolvedWorkspace.saveTaskEvent(task);
        importedTasks++;
      }
      await resolvedWorkspace.refresh();
    }
    await cloud?.refreshPendingDirtyCount();

    if (!context.mounted) return;
    final parts = <String>[
      if (importedCourses > 0) '$importedCourses 条排课',
      if (importedTasks > 0) '$importedTasks 条 DDL/考试',
    ];
    AppToast.show(
      context,
      '已导入 ${parts.join('、')} 到「${scheduleProvider.activeSet?.name ?? '当前课表'}」',
    );
  }

  static Future<String> _readUtf8File(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw const IcsParseException('找不到所选 .ics 日历文件');
    }
    final length = await file.length();
    if (length == 0) {
      throw const IcsParseException('.ics 文件为空');
    }
    if (length > IcsImportService.maxFileBytes) {
      throw const IcsParseException('.ics 文件过大，最大支持 10 MB');
    }
    final bytes = await file.readAsBytes();
    return _decodeUtf8Bytes(bytes);
  }

  static String _decodeUtf8Bytes(List<int> bytes) {
    if (bytes.isEmpty) {
      throw const IcsParseException('.ics 文件为空');
    }
    if (bytes.length > IcsImportService.maxFileBytes) {
      throw const IcsParseException('.ics 文件过大，最大支持 10 MB');
    }
    var data = bytes;
    if (data.length >= 3 &&
        data[0] == 0xEF &&
        data[1] == 0xBB &&
        data[2] == 0xBF) {
      data = data.sublist(3);
    }
    try {
      return utf8.decode(data, allowMalformed: false);
    } on FormatException catch (e) {
      throw IcsParseException('.ics 文件不是有效的 UTF-8 文本：${e.message}');
    }
  }

  static Future<void> _showEmptyResultDialog(
    BuildContext context,
    IcsImportResult result,
  ) {
    final ws = WorkspaceColors.of(context);
    final cs = Theme.of(context).colorScheme;
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('未识别到可导入的课程或日程'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '共读取到 ${result.totalEventCount} 条日历事件，但均未匹配当前学期时间范围或有效节次。',
                style: TextStyle(fontSize: 13, color: cs.onSurface),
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
                      for (final warning in result.warnings)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            '• $warning',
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
    IcsImportResult result, {
    required String semesterName,
    required bool canImportTasks,
  }) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final ws = WorkspaceColors.of(ctx);
        return AlertDialog(
          title: const Text('导入系统日历 (.ics)'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (result.calendarName != null &&
                    result.calendarName!.isNotEmpty) ...[
                  Text('日历来源：${result.calendarName}'),
                  const SizedBox(height: 4),
                ],
                Text('导入至当前学期：$semesterName'),
                const SizedBox(height: 4),
                Text('课程排课：${result.courses.length} 条'),
                Text(
                  canImportTasks
                      ? 'DDL / 考试：${result.tasks.length} 条'
                      : 'DDL / 考试：${result.tasks.length} 条（当前页面未连接待办空间，仅导入排课）',
                ),
                if (result.courses.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  const Text(
                    '课程预览：',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  for (final course in result.courses.take(6))
                    Padding(
                      padding: const EdgeInsets.only(left: 8, top: 2),
                      child: Text(
                        '• ${course.name}（${weekdayNames[(course.day - 1).clamp(0, 6)]} '
                        '第${course.startPeriod}-${course.endPeriod}节）',
                      ),
                    ),
                  if (result.courses.length > 6)
                    Padding(
                      padding: const EdgeInsets.only(left: 8, top: 2),
                      child: Text(
                        '… 等共 ${result.courses.length} 条排课',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
                if (result.tasks.isNotEmpty && canImportTasks) ...[
                  const SizedBox(height: 12),
                  const Text(
                    'DDL / 考试预览：',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  for (final task in result.tasks.take(4))
                    Padding(
                      padding: const EdgeInsets.only(left: 8, top: 2),
                      child: Text(
                        '• ${task.title}（${DateFormat('M/d HH:mm').format(task.dueAt)}）',
                      ),
                    ),
                  if (result.tasks.length > 4)
                    Padding(
                      padding: const EdgeInsets.only(left: 8, top: 2),
                      child: Text(
                        '… 等共 ${result.tasks.length} 条 DDL / 考试',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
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
                        for (final warning in result.warnings)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Text(
                              '• $warning',
                              style: TextStyle(fontSize: 12, color: ws.exam),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Text(
                  '说明：将追加导入到当前学期，不会覆盖或删除已有课程与日程。',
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

import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:file_picker/file_picker.dart';
import 'package:intl/intl.dart';
import '../../providers/ai_chat_provider.dart';
import '../../providers/cloud_sync_provider.dart';
import '../../providers/schedule_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../services/ics_export_service.dart';
import '../../services/ics_import_helper.dart';
import '../../services/schedule_backup_file_service.dart';
import '../../services/schedule_data_validator.dart';
import '../../services/tabular_schedule_import_helper.dart';
import '../../services/user_file_save_service.dart';
import '../../services/wakeup_bin_import_helper.dart';
import '../../theme/app_theme.dart';
import '../../utils/provider_extensions.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/restore_points_dialog.dart';
import '../ai/ai_chat_page.dart';
import 'settings_widgets.dart';

class DataSection extends StatelessWidget {
  const DataSection({super.key});

  void _exportData(BuildContext context, ScheduleProvider provider) async {
    try {
      final rootOverlay = Overlay.maybeOf(context, rootOverlay: true);
      final jsonStr = await provider.exportJson();
      if (!context.mounted) return;

      final timestamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
      final fileName = 'schedule_backup_$timestamp.json';
      final savedPath = await ScheduleBackupFileService.platform()
          .saveJsonWithPath(jsonContent: jsonStr, fileName: fileName);
      if (savedPath == null || !context.mounted) return;

      final savedLabel = UserFileSaveService.formatSavedPathLabel(
        savedPath,
        fallbackFileName: fileName,
      );
      void showSavedToast() {
        if (!context.mounted) return;
        AppToast.show(
          context,
          '已导出全量备份：$savedLabel',
          duration: const Duration(milliseconds: 4000),
          overlay: rootOverlay,
        );
      }

      if (!kIsWeb && Platform.isAndroid) {
        WidgetsBinding.instance.addPostFrameCallback((_) => showSavedToast());
      } else {
        showSavedToast();
      }
    } catch (e) {
      if (!context.mounted) return;
      _showError(context, '导出失败: $e');
    }
  }

  void _importData(BuildContext context, ScheduleProvider provider) async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: Platform.isAndroid ? FileType.any : FileType.custom,
        allowedExtensions: Platform.isAndroid ? null : ['json'],
      );
      if (result == null || result.files.isEmpty) return;

      final filePath = result.files.first.path;
      if (filePath == null) return;

      if (!context.mounted) return;

      final file = File(filePath);
      if (!await file.exists()) {
        if (!context.mounted) return;
        _showError(context, '文件不存在');
        return;
      }
      final jsonStr = await file.readAsString();

      if (!context.mounted) return;
      final confirmed = await _showImportPreview(context, jsonStr);
      if (confirmed != true) return;

      if (!context.mounted) return;

      final workspace = context.tryRead<WorkspaceProvider>();
      final cloud = context.tryRead<CloudSyncProvider>();
      final importResult = await provider.importJson(jsonStr);
      await workspace?.refresh();
      await cloud?.refreshPendingDirtyCount();
      if (context.mounted) {
        final isV3 = importResult['isV3'] == true;
        final msg = isV3
            ? '导入成功：${importResult['semestersCount'] ?? 0} 学期、'
                  '${importResult['subjectsCount'] ?? 0} 门课程、'
                  '${importResult['coursesCount'] ?? 0} 条排课、'
                  '${importResult['tasksCount'] ?? 0} 条 DDL/考试、'
                  '${importResult['notesCount'] ?? 0} 篇笔记、'
                  '${importResult['quizzesCount'] ?? 0} 道题'
            : '导入成功: ${importResult['coursesCount'] ?? 0} 门课程, '
                  '${importResult['setsCount'] ?? 0} 个课表集';
        AppToast.show(context, msg);
      }
    } catch (e) {
      if (!context.mounted) return;
      _showError(context, '导入失败: $e');
    }
  }

  Future<bool?> _showImportPreview(BuildContext context, String jsonStr) async {
    try {
      final envelope = ScheduleDataValidator.parseAnyBackupJson(jsonStr);
      if (!context.mounted) return false;

      if (envelope.isV3) {
        final v3 = envelope.v3!;
        final previewNames = v3.previewSubjectNames;
        return showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('全量备份导入预览 (v3.0)'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('学期：${v3.semesters.length} 个'),
                  Text('课程：${v3.subjects.length} 门 · 排课：${v3.scheduleSlots.length} 条'),
                  Text('作息时间段：${v3.semesterTimeSlots.length} 条'),
                  Text('DDL 与考试：${v3.taskEvents.length} 条'),
                  Text('课程笔记：${v3.courseNotes.length} 篇'),
                  Text(
                    '刷题题库：${v3.quizQuestions.length} 道 · 作答记录：${v3.quizAttempts.length} 条',
                  ),
                  if (previewNames.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    const Text(
                      '课程预览:',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 4),
                    for (final name in previewNames)
                      Padding(
                        padding: const EdgeInsets.only(left: 8, top: 2),
                        child: Text('• $name'),
                      ),
                    if (v3.subjects.length > 5)
                      Padding(
                        padding: const EdgeInsets.only(left: 8, top: 2),
                        child: Text(
                          '... 等共 ${v3.subjects.length} 门',
                          style: TextStyle(
                            color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                            fontSize: 12,
                          ),
                        ),
                      ),
                  ],
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: WorkspaceColors.of(ctx).examBg,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.shield_outlined,
                          size: 16,
                          color: WorkspaceColors.of(ctx).exam,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '导入将替换当前全部工作台数据；执行前会自动保存一份当前数据的本地安全恢复点。',
                            style: TextStyle(
                              fontSize: 12,
                              color: WorkspaceColors.of(ctx).exam,
                            ),
                          ),
                        ),
                      ],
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
                child: const Text('确认覆盖导入'),
              ),
            ],
          ),
        );
      }

      final legacy = envelope.legacy!;
      final courseNames = legacy.courses
          .take(5)
          .map((c) => c.name)
          .where((n) => n.isNotEmpty)
          .toList();

      return showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('旧版备份导入预览 (v${legacy.version})'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('版本: v${legacy.version}（仅含课表）'),
                const SizedBox(height: 4),
                Text('排课数量: ${legacy.courses.length} 条'),
                Text('课表集: ${legacy.isLegacy ? 1 : legacy.scheduleSets.length} 个'),
                Text('时间段: ${legacy.timeSlots.length} 个'),
                if (courseNames.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  const Text(
                    '课程预览:',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 4),
                  for (final name in courseNames)
                    Padding(
                      padding: const EdgeInsets.only(left: 8, top: 2),
                      child: Text('• $name'),
                    ),
                  if (legacy.courses.length > 5)
                    Padding(
                      padding: const EdgeInsets.only(left: 8, top: 2),
                      child: Text(
                        '... 等共 ${legacy.courses.length} 条',
                        style: TextStyle(
                          color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                          fontSize: 12,
                        ),
                      ),
                    ),
                ],
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: WorkspaceColors.of(ctx).urgentBg,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.warning_amber,
                        size: 16,
                        color: WorkspaceColors.of(ctx).urgent,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '该旧版备份不包含 DDL、课程笔记与刷题题库，继续覆盖将清空这些学习数据（执行前会自动创建当前数据的 v3 安全恢复点）。',
                          style: TextStyle(
                            fontSize: 12,
                            color: WorkspaceColors.of(ctx).urgent,
                          ),
                        ),
                      ),
                    ],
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
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(ctx).colorScheme.error,
              ),
              child: const Text('确认覆盖导入'),
            ),
          ],
        ),
      );
    } on ScheduleDataValidationException catch (e) {
      _showError(context, '备份校验失败：${e.message}');
      return false;
    } catch (e) {
      _showError(context, 'JSON 格式错误，无法预览: $e');
      return false;
    }
  }

  Future<void> _clearAllData(
    BuildContext context,
    ScheduleProvider provider,
  ) async {
    final setName = provider.activeSet?.name ?? '当前课表';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认清除'),
        content: Text('此操作只会删除“$setName”中的所有课程，不可恢复。确定继续？'),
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
            child: const Text('清除'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await provider.clearAllCourses();
      if (context.mounted) {
        AppToast.show(context, '已清空「$setName」的课程');
      }
    }
  }

  void _showError(BuildContext context, String msg) {
    if (!context.mounted) return;
    AppToast.show(context, msg, isError: true);
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.read<ScheduleProvider>();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle(title: '数据管理'),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.file_upload_outlined),
                title: const Text('导出全量数据 (v3.0)'),
                subtitle: const Text('导出全部学期、课程、作息、DDL、笔记与题库为 JSON'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _exportData(context, provider),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.event_available_outlined),
                title: const Text('导出系统日历 (.ics)'),
                subtitle: const Text(
                  '导出为标准日历格式文件，可供 Apple / Google / Outlook 日历导入',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => IcsExportService.exportInteractive(
                  context,
                  schedule: provider,
                  workspace: context.tryRead<WorkspaceProvider>(),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.event_note_outlined),
                title: const Text('导入系统日历 (.ics)'),
                subtitle: const Text(
                  '离线解析标准日历文件，追加导入课程排课与 DDL / 考试到当前学期',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => IcsImportHelper.importFromIcs(
                  context,
                  provider,
                  workspaceProvider: context.tryRead<WorkspaceProvider>(),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.table_view_outlined),
                title: const Text('导入 Excel / CSV 课表（离线）'),
                subtitle: const Text(
                  '零额度离线解析教务二维矩阵或清单式 .xlsx / .csv 课表文件',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => TabularScheduleImportHelper.importFromFile(
                  context,
                  provider,
                  workspaceProvider: context.tryRead<WorkspaceProvider>(),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.file_download_outlined),
                title: const Text('导入数据'),
                subtitle: const Text('从 JSON 备份恢复（覆盖前自动保存本地安全恢复点）'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _importData(context, provider),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.history_rounded),
                title: const Text('本地安全恢复点'),
                subtitle: const Text('查看最近 5 份自动快照，支持手动新建与一键回滚'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => RestorePointsDialog.show(context),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.file_open_outlined),
                title: const Text('导入 WakeUp 课表 (.bin)'),
                subtitle: const Text('原生解析 WakeUp 导出文件并新建独立学期'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => WakeupBinImportHelper.importFromWakeupBin(
                  context,
                  provider,
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.table_chart_outlined),
                title: const Text('导入 Excel (.xlsx) / PDF / 课表截图'),
                subtitle: const Text('在 AI 助手中上传教务导出文件或截图，自动识别并确认写入'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  context.tryRead<AiChatProvider>()?.setDraftPrompt(
                    '请帮我解析我上传的课表文件（.xlsx / .pdf / 截图），提取全部排课并生成确认草案。',
                  );
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (aiCtx) => AiChatPage(
                        onOpenAiSettings: () => Navigator.of(aiCtx).pop(),
                      ),
                    ),
                  );
                },
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.auto_awesome_outlined),
                title: const Text('载入全量体验演示数据'),
                subtitle: const Text('清空旧数据，生成 2026 秋季课表、DDL、笔记与刷题题库'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () async {
                  final ok = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: const Text('替换为全量演示数据？'),
                      content: const Text(
                        '将清空当前所有本地课表与记录，并生成一套完整体验数据。'
                        '执行前若检测到现有学习数据，将自动保存一份本地安全恢复点以便随时回滚。',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: const Text('取消'),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: const Text('确认载入'),
                        ),
                      ],
                    ),
                  );
                  if (ok != true || !context.mounted) return;
                  final workspace = context.tryRead<WorkspaceProvider>();
                  final cloud = context.tryRead<CloudSyncProvider>();
                  final restorePointPath =
                      await provider.resetToDemoWorkspace();
                  await workspace?.refresh();
                  await cloud?.refreshPendingDirtyCount();
                  if (!context.mounted) return;
                  AppToast.show(
                    context,
                    restorePointPath != null
                        ? '已载入 2026 秋季全量体验数据（已自动保存原数据本地安全恢复点）'
                        : '已载入 2026 秋季全量体验数据',
                  );
                },
              ),
              const Divider(height: 1),
              ListTile(
                leading: Icon(
                  Icons.delete_outline,
                  color: Theme.of(context).colorScheme.error,
                ),
                title: Text(
                  '清空当前课表课程',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
                subtitle: const Text('保留其他课表集和时间设置'),
                trailing: Icon(
                  Icons.chevron_right,
                  color: Theme.of(context).colorScheme.error,
                ),
                onTap: () => _clearAllData(context, provider),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
      ],
    );
  }
}

import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:file_picker/file_picker.dart';
import 'package:intl/intl.dart';
import '../../providers/schedule_provider.dart';
import '../../services/schedule_backup_file_service.dart';
import '../../services/wakeup_bin_import_helper.dart';
import 'settings_widgets.dart';

class DataSection extends StatelessWidget {
  const DataSection({super.key});

  void _exportData(BuildContext context, ScheduleProvider provider) async {
    try {
      final jsonStr = await provider.exportJson();
      if (!context.mounted) return;

      final timestamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
      final fileName = 'schedule_backup_$timestamp.json';
      final saved = await ScheduleBackupFileService.platform().saveJson(
        jsonContent: jsonStr,
        fileName: fileName,
      );
      if (!saved || !context.mounted) return;

      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已保存：$fileName')));
    } catch (e) {
      if (!context.mounted) return;
      _showError(context, '导出失败: $e');
    }
  }

  void _importData(BuildContext context, ScheduleProvider provider) async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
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

      final importResult = await provider.importJson(jsonStr);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '导入成功: ${importResult['coursesCount'] ?? 0} 门课程, '
              '${importResult['setsCount'] ?? 0} 个课表集',
            ),
          ),
        );
      }
    } catch (e) {
      if (!context.mounted) return;
      _showError(context, '导入失败: $e');
    }
  }

  Future<bool?> _showImportPreview(BuildContext context, String jsonStr) async {
    try {
      final decoded = json.decode(jsonStr) as Map<String, dynamic>;
      final version = decoded['version'] ?? '1.0';
      final courses = decoded['courses'] as List? ?? [];
      final sets = decoded['scheduleSets'] as List? ?? [];
      final coursesCount = courses.length;
      final setsCount = sets.length;
      final courseNames = courses
          .take(5)
          .map((c) => (c as Map<String, dynamic>)['name']?.toString() ?? '')
          .where((n) => n.isNotEmpty)
          .toList();

      if (!context.mounted) return false;

      return showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('导入预览'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('版本: $version'),
              const SizedBox(height: 4),
              Text('课程数量: $coursesCount 门'),
              Text('课表集: $setsCount 个'),
              Text('时间段: ${(decoded['timeSlots'] as List?)?.length ?? 0} 个'),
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
                if (courses.length > 5)
                  Padding(
                    padding: const EdgeInsets.only(left: 8, top: 2),
                    child: Text(
                      '... 等共 ${courses.length} 门',
                      style: TextStyle(color: Colors.grey[600], fontSize: 12),
                    ),
                  ),
              ],
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.orange.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.warning_amber,
                      size: 16,
                      color: Colors.orange,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '导入将替换当前所有数据',
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.orange[800],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确认导入'),
            ),
          ],
        ),
      );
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
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('清除'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await provider.clearAllCourses();
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('已清空“$setName”的课程')));
      }
    }
  }

  void _showError(BuildContext context, String msg) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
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
                title: const Text('导出数据'),
                subtitle: const Text('将所有数据导出为 JSON 文件'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _exportData(context, provider),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.file_download_outlined),
                title: const Text('导入数据'),
                subtitle: const Text('从 JSON 文件恢复数据 (将覆盖现有数据)'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _importData(context, provider),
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
                leading: const Icon(Icons.auto_awesome_outlined),
                title: const Text('载入全量体验演示数据'),
                subtitle: const Text('清空旧数据，生成 2026 秋季课表、DDL、笔记与刷题题库'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () async {
                  final ok = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: const Text('替换为全量演示数据？'),
                      content: const Text('将清空当前所有本地课表与记录，并生成一套完整体验数据。'),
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
                  await provider.resetToDemoWorkspace();
                },
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.delete_outline, color: Colors.red),
                title: const Text(
                  '清空当前课表课程',
                  style: TextStyle(color: Colors.red),
                ),
                subtitle: const Text('保留其他课表集和时间设置'),
                trailing: const Icon(Icons.chevron_right, color: Colors.red),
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

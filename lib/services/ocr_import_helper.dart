import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/settings_provider.dart';
import '../widgets/ai_consent_dialog.dart';
import '../widgets/app_toast.dart';
import 'ai_gateway_service.dart';
import 'ocr_import_service.dart';

class OcrImportHelper {
  static Future<void> importFromOcr(
    BuildContext context,
    ScheduleProvider provider,
    SettingsProvider settings,
  ) async {
    final rootNavigator = Navigator.of(context, rootNavigator: true);
    var loadingOpen = false;
    try {
      CloudSyncProvider? cloud;
      try {
        cloud = context.read<CloudSyncProvider>();
      } on ProviderNotFoundException {
        cloud = null;
      }

      final gatewayConfig = settings.buildAiGatewayConfig(
        userAccessToken: cloud?.session?.accessToken,
      );
      if (!gatewayConfig.isReady) {
        AppToast.show(
          context,
          settings.aiRouteMode.name == 'serverManaged'
              ? '请先登录云端账号使用官方 AI 额度，或在设置中切换为自备 API Key'
              : '请先在「设置 → AI 与云同步」配置 DeepSeek / OpenAI API Key',
          isError: true,
        );
        return;
      }

      final result = await FilePicker.platform.pickFiles(type: FileType.image);
      if (result == null || result.files.isEmpty) return;

      final filePath = result.files.first.path;
      if (filePath == null || !context.mounted) return;

      final consented = await AiConsentDialog.ensureConsented(
        context,
        settings: settings,
        routeMode: gatewayConfig.routeMode,
        dataScopeSummary: '你本次手动选择的课表截图图像（仅用于识别课程网格结构）。',
      );
      if (!consented || !context.mounted) return;

      showDialog<void>(
        context: context,
        useRootNavigator: true,
        barrierDismissible: false,
        builder: (_) => const AlertDialog(
          content: Row(
            children: [
              SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2.2),
              ),
              SizedBox(width: 16),
              Expanded(child: Text('正在调用视觉大模型解析课表截图…')),
            ],
          ),
        ),
      );
      loadingOpen = true;

      final courses = await OcrImportService.parseImageWithGateway(
        imagePath: filePath,
        gateway: UnifiedAiGateway(
          config: gatewayConfig,
          tokenProvider: cloud?.ensureValidAccessToken,
        ),
      );

      if (loadingOpen && rootNavigator.mounted) {
        rootNavigator.pop();
        loadingOpen = false;
      }
      if (!context.mounted) return;

      if (courses.isEmpty) {
        AppToast.show(context, '未从截图中识别到任何课程', isError: true);
        return;
      }

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('识别到 ${courses.length} 条排课'),
          content: SizedBox(
            width: 400,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 320),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: courses.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (_, index) {
                  final c = courses[index];
                  return ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      c.name,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      '周${c.day} 第${c.startPeriod}–${c.endPeriod}节'
                      '${c.room.isNotEmpty ? ' · ${c.room}' : ''}'
                      '${c.teacher.isNotEmpty ? ' · ${c.teacher}' : ''}',
                    ),
                  );
                },
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('导入到当前学期'),
            ),
          ],
        ),
      );

      if (confirmed == true) {
        final importedCount = await provider.importCoursesToActiveSet(courses);
        if (context.mounted) {
          AppToast.show(
            context,
            importedCount == 0
                ? '没有发现新课程，已自动跳过重复排课'
                : '已成功导入 $importedCount 条排课记录',
          );
        }
      }
    } catch (e) {
      if (loadingOpen && rootNavigator.mounted) {
        rootNavigator.pop();
        loadingOpen = false;
      }
      if (context.mounted) {
        AppToast.show(context, '识图导入失败：$e', isError: true);
      }
    }
  }
}

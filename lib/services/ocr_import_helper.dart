import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../pages/settings_page.dart';
import '../pages/workspace/account_auth_dialog.dart';
import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/settings_provider.dart';
import '../widgets/ai_consent_dialog.dart';
import '../widgets/app_toast.dart';
import 'ai_gateway_service.dart';
import 'ocr_import_service.dart';
import 'server_contracts.dart';

class OcrImportHelper {
  static Future<void> importFromOcr(
    BuildContext context,
    ScheduleProvider provider,
    SettingsProvider settings, {
    VoidCallback? onOpenAiSettings,
  }) async {
    final rootNavigator = Navigator.of(context, rootNavigator: true);
    var loadingOpen = false;
    try {
      CloudSyncProvider? cloud;
      try {
        cloud = context.read<CloudSyncProvider>();
      } on ProviderNotFoundException {
        cloud = null;
      }

      var gatewayConfig = settings.buildAiGatewayConfig(
        userAccessToken: cloud?.session?.accessToken,
      );
      if (!gatewayConfig.isReady) {
        final isServerManaged =
            settings.aiRouteMode == AiRouteMode.serverManaged;
        final canQuickLogin =
            isServerManaged &&
            settings.hasCloudServerConfig &&
            !(cloud?.isLoggedIn ?? false);

        if (canQuickLogin) {
          final action = await showDialog<String>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('登录后启用免费 AI 识图'),
              content: const Text(
                '当前已就绪官方云端识图服务，登录后即可使用每日免费多模态额度（支持截图自动识别课程）；也可切换为「自备 API Key」。',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, 'cancel'),
                  child: const Text('稍后再说'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(ctx, 'settings'),
                  child: const Text('切换自备 Key'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, 'login'),
                  child: const Text('立即登录 / 注册'),
                ),
              ],
            ),
          );
          if (!context.mounted) return;
          if (action == 'settings') {
            if (onOpenAiSettings != null) {
              onOpenAiSettings();
            } else {
              await Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const SettingsPage()),
              );
            }
            return;
          }
          if (action != 'login') return;
          final loggedIn = await AccountAuthDialog.show(
            context,
            onOpenServerSettings: onOpenAiSettings,
          );
          if (loggedIn != true || !context.mounted) return;
          gatewayConfig = settings.buildAiGatewayConfig(
            userAccessToken: cloud?.session?.accessToken,
          );
          if (!gatewayConfig.isReady) return;
        } else {
          final goConfig = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('尚未配置 AI 识图引擎'),
              content: Text(
                isServerManaged
                    ? '当前为官方托管模式，需先配置云端地址并登录账号；你也可以在设置中切换为「自备 API Key」直连 DeepSeek / OpenAI 视觉模型。'
                    : '使用 AI 识图导入课表前，请先在设置中填写支持视觉识别的 API Key 与模型名称。',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('稍后再说'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('前往配置 AI'),
                ),
              ],
            ),
          );
          if (goConfig == true && context.mounted) {
            if (onOpenAiSettings != null) {
              onOpenAiSettings();
            } else {
              await Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const SettingsPage()),
              );
            }
          }
          return;
        }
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
        builder: (_) => const PopScope(
          canPop: false,
          child: AlertDialog(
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
        AppToast.show(
          context,
          UnifiedAiGateway.sanitizeUserErrorMessage(
            e,
            fallback: '识图导入失败，请检查网络或图片格式后重试',
          ),
          isError: true,
        );
      }
    }
  }
}

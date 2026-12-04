import 'package:flutter/material.dart';

import '../providers/settings_provider.dart';
import '../services/server_contracts.dart';

/// 统一的第三方 AI 数据外发告知与首次授权弹窗（P1-20）。
/// 覆盖全局 AI 工作台、提纲出题与课表识图三大 AI 入口。
class AiConsentDialog {
  AiConsentDialog._();

  static Future<bool> ensureConsented(
    BuildContext context, {
    required SettingsProvider settings,
    required AiRouteMode routeMode,
    required String dataScopeSummary,
  }) async {
    if (settings.hasAiDataConsentFor(routeMode)) return true;

    final recipient = settings.describeAiRecipient(routeMode);
    final approved = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.privacy_tip_outlined, size: 22),
              SizedBox(width: 8),
              Expanded(child: Text('AI 数据外发告知与确认')),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '为完成本次智能解析，应用会将以下数据发送至外部 AI 模型服务：',
                  style: TextStyle(fontSize: 13, color: cs.onSurface),
                ),
                const SizedBox(height: 10),
                Text(
                  '• 接收服务：$recipient',
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '• 外发范围：$dataScopeSummary',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: cs.onSurfaceVariant,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '• 本地可控：解析结果均需你确认后才会写入本地数据库；你可随时在「设置 → AI 与云同步」关闭上下文共享或撤回授权。',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurfaceVariant,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('暂不发送'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('知晓并授权发送'),
            ),
          ],
        );
      },
    );

    if (approved == true) {
      await settings.setAiDataConsent(routeMode, true);
      return true;
    }
    return false;
  }
}

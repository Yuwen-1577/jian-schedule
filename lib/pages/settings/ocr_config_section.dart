import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../providers/cloud_sync_provider.dart';
import '../../providers/schedule_provider.dart';
import '../../providers/settings_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../services/ai_gateway_service.dart';
import '../../services/server_contracts.dart';
import '../../theme/app_theme.dart';
import '../../utils/provider_extensions.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/motion_widgets.dart';
import '../../widgets/server_health_dialog.dart';
import '../../widgets/sync_conflicts_dialog.dart';
import '../workspace/account_auth_dialog.dart';
import 'settings_widgets.dart';

/// 手机端设置页的「账号云同步 + 统一 AI 引擎」配置区（与桌面两栏设置共享同一套状态与服务）。
class OcrConfigSection extends StatefulWidget {
  const OcrConfigSection({super.key});

  @override
  State<OcrConfigSection> createState() => _OcrConfigSectionState();
}

class _OcrConfigSectionState extends State<OcrConfigSection> {
  bool _testingAi = false;

  void _editTextField(
    BuildContext context,
    String title,
    String initialValue,
    Future<void> Function(String) onSave, {
    bool isPassword = false,
    String? hint,
  }) {
    final controller = TextEditingController(text: initialValue);
    var saving = false;
    // UI-03：OwnedControllersScope 在弹窗退场动画结束后再释放 controller，避免退出期 UAF
    showDialog<void>(
      context: context,
      builder: (ctx) => OwnedControllersScope(
        controllers: [controller],
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: Text('修改 $title'),
            content: TextField(
              controller: controller,
              obscureText: isPassword,
              decoration: InputDecoration(hintText: hint ?? '请输入 $title'),
            ),
            actions: [
              TextButton(
                onPressed: saving ? null : () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: saving
                    ? null
                    : () async {
                        setDialogState(() => saving = true);
                        try {
                          await onSave(controller.text.trim());
                          if (ctx.mounted) Navigator.pop(ctx);
                        } catch (e) {
                          if (ctx.mounted) {
                            setDialogState(() => saving = false);
                            AppToast.show(ctx, '保存失败：$e', isError: true);
                          }
                        }
                      },
                child: Text(saving ? '保存中…' : '保存'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _editServerConfig(BuildContext context, SettingsProvider settings) {
    final urlCtrl = TextEditingController(text: settings.supabaseUrl);
    final keyCtrl = TextEditingController(text: settings.supabaseAnonKey);
    var saving = false;
    // UI-03：OwnedControllersScope 在弹窗退场动画结束后释放控制器
    showDialog<void>(
      context: context,
      builder: (ctx) => OwnedControllersScope(
        controllers: [urlCtrl, keyCtrl],
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: const Text('配置云端服务 (Supabase)'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: urlCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Supabase Project URL',
                    hintText: 'https://xxxx.supabase.co',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: keyCtrl,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'Supabase Anon Key',
                    hintText: 'eyJhbGciOi...',
                  ),
                ),
              ],
            ),
            actions: [
              if (settings.hasBuiltInCloudServerConfig &&
                  !settings.isUsingBuiltInCloudServerConfig)
                TextButton(
                  onPressed: saving
                      ? null
                      : () async {
                          setDialogState(() => saving = true);
                          try {
                            await settings.resetToBuiltInCloudServerConfig();
                            if (ctx.mounted) Navigator.pop(ctx);
                            if (context.mounted) {
                              AppToast.show(context, '已恢复官方默认云服务地址');
                            }
                          } catch (e) {
                            if (ctx.mounted) {
                              setDialogState(() => saving = false);
                              AppToast.show(ctx, '恢复失败：$e', isError: true);
                            }
                          }
                        },
                  child: const Text('恢复官方默认'),
                ),
              TextButton(
                onPressed: saving ? null : () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: saving
                    ? null
                    : () async {
                        setDialogState(() => saving = true);
                        try {
                          await settings.setCloudServerConfig(
                            url: urlCtrl.text.trim(),
                            anonKey: keyCtrl.text.trim(),
                          );
                          if (ctx.mounted) Navigator.pop(ctx);
                          if (context.mounted) {
                            AppToast.show(context, '云端服务地址已保存');
                          }
                        } catch (e) {
                          if (ctx.mounted) {
                            setDialogState(() => saving = false);
                            AppToast.show(ctx, '保存失败：$e', isError: true);
                          }
                        }
                      },
                child: Text(saving ? '保存中…' : '保存'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _testAiConnection() async {
    final settings = context.read<SettingsProvider>();
    final cloud = context.tryRead<CloudSyncProvider>();
    final config = settings.buildAiGatewayConfig(
      userAccessToken: cloud?.session?.accessToken,
    );
    if (!config.isReady &&
        config.routeMode == AiRouteMode.serverManaged &&
        settings.hasCloudServerConfig &&
        !(cloud?.isLoggedIn ?? false)) {
      final loggedIn = await AccountAuthDialog.show(
        context,
        onOpenServerSettings: () => _editServerConfig(context, settings),
      );
      if (loggedIn != true || !mounted) return;
    }
    final refreshedConfig = settings.buildAiGatewayConfig(
      userAccessToken: context.tryRead<CloudSyncProvider>()?.session?.accessToken,
    );
    setState(() => _testingAi = true);
    try {
      final reply = await UnifiedAiGateway(
        config: refreshedConfig,
        tokenProvider: cloud?.ensureValidAccessToken,
      ).ping();
      if (!mounted) return;
      AppToast.show(
        context,
        'AI 连接正常（回复：${reply.length > 18 ? '${reply.substring(0, 18)}…' : reply}）',
      );
    } catch (e) {
      if (!mounted) return;
      AppToast.show(
        context,
        '连接测试失败：${UnifiedAiGateway.sanitizeUserErrorMessage(e)}',
        isError: true,
      );
    } finally {
      if (mounted) setState(() => _testingAi = false);
    }
  }

  Future<void> _confirmSignOut(CloudSyncProvider cloud) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出云同步账号？'),
        content: const Text('退出后仅断开云端同步凭证，本机所有课表、笔记与题库数据均会完整保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认退出'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await cloud.signOut();
    if (mounted) AppToast.show(context, '已退出登录');
  }

  Future<void> _syncNow(CloudSyncProvider cloud) async {
    final schedule = context.read<ScheduleProvider>();
    final workspace = context.read<WorkspaceProvider>();
    try {
      final summary = await cloud.syncNow(
        onDataMerged: () {
          schedule.loadData();
          workspace.refresh();
        },
      );
      if (mounted) {
        AppToast.show(
          context,
          summary.conflictCount > 0
              ? '云同步完成（上传 ${summary.pushedCount} 条，拉取 ${summary.pulledCount} 条，发现 ${summary.conflictCount} 条冲突可查看）'
              : '云同步完成（上传 ${summary.pushedCount} 条，拉取 ${summary.pulledCount} 条）',
        );
      }
    } catch (e) {
      if (mounted) AppToast.show(context, '同步失败：$e', isError: true);
    }
  }

  void _showApiTutorial(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('AI 模式说明'),
        content: const SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '统一支持「官方托管额度」与「自备模型密钥」双模式，同时驱动课表识图与 Markdown 提纲出题。',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              SizedBox(height: 12),
              Text('• 官方托管：登录简课表账号后即享每日免费额度，无需配置任何密钥。'),
              SizedBox(height: 4),
              Text('• 自备 Key：支持 DeepSeek、阿里云百炼、OpenAI 等任意兼容协议接口。'),
              SizedBox(height: 4),
              Text('• 如在 platform.deepseek.com 申请 Key，填入即可无限量使用。'),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('明白了'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final settings = context.watch<SettingsProvider>();
    final cloud = context.tryWatch<CloudSyncProvider>();

    final loggedIn = cloud?.isLoggedIn ?? false;
    final isSyncing = cloud?.status == CloudSyncStatus.syncing;
    final isServerMode = settings.aiRouteMode == AiRouteMode.serverManaged;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle(title: '账号与云同步'),
        Card(
          child: Column(
            children: [
              if (loggedIn && cloud != null) ...[
                ListTile(
                  leading: Icon(
                    cloud.isSessionExpired
                        ? Icons.lock_clock_outlined
                        : cloud.status == CloudSyncStatus.error
                        ? Icons.cloud_off_outlined
                        : Icons.cloud_done_outlined,
                    color: cloud.isSessionExpired ||
                            cloud.status == CloudSyncStatus.error
                        ? cs.error
                        : cs.primary,
                  ),
                  title: Text(cloud.session!.email),
                  subtitle: Text(
                    cloud.isSessionExpired
                        ? '登录凭证已过期，请重新登录以恢复同步'
                        : cloud.lastError != null
                        ? '同步失败：${cloud.lastError}'
                        : [
                            if (cloud.lastSyncedAt != null)
                              '上次同步：${DateFormat('M/d HH:mm').format(cloud.lastSyncedAt!)}'
                            else
                              '已连接多端云同步',
                            if (cloud.pendingDirtyCount > 0)
                              '待上传 ${cloud.pendingDirtyCount} 项',
                          ].join(' · '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: cloud.isSessionExpired
                      ? FilledButton.tonal(
                          onPressed: () => AccountAuthDialog.show(
                            context,
                            onOpenServerSettings: () =>
                                _editServerConfig(context, settings),
                          ),
                          child: const Text('重登'),
                        )
                      : FilledButton.tonal(
                          onPressed: isSyncing ? null : () => _syncNow(cloud),
                          child: Text(isSyncing ? '同步中' : '同步'),
                        ),
                ),
                if (cloud.hasConflicts) ...[
                  const Divider(height: 1),
                  ListTile(
                    leading: Icon(
                      Icons.compare_arrows_rounded,
                      color: Theme.of(context).colorScheme.tertiary,
                    ),
                    title: Text('待处理同步冲突（${cloud.conflictCount} 条）'),
                    subtitle: const Text('点击查看云端收敛记录或恢复本机版本'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => SyncConflictsDialog.show(context),
                  ),
                ],
                const Divider(height: 1),
                ListTile(
                  leading: Icon(Icons.logout_rounded, color: cs.error),
                  title: Text('退出账号', style: TextStyle(color: cs.error)),
                  subtitle: const Text('仅断开同步凭证，不删除本机数据'),
                  onTap: isSyncing ? null : () => _confirmSignOut(cloud),
                ),
              ] else
                ListTile(
                  leading: Icon(Icons.cloud_sync_outlined, color: cs.primary),
                  title: const Text('登录 / 注册云同步账号'),
                  subtitle: const Text('Android 与 Windows 双向增量同步'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => AccountAuthDialog.show(
                    context,
                    onOpenServerSettings: () =>
                        _editServerConfig(context, settings),
                  ),
                ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.dns_outlined),
                title: const Text('云端服务地址 (Supabase)'),
                subtitle: Text(
                  settings.hasCloudServerConfig
                      ? settings.supabaseUrl
                      : '未配置（本地离线可用；自建后端可点击填写）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.edit, size: 18),
                onTap: () => _editServerConfig(context, settings),
              ),
              const Divider(height: 1),
              ListTile(
                leading: Icon(
                  Icons.monitor_heart_outlined,
                  color: settings.hasCloudServerConfig
                      ? cs.primary
                      : cs.onSurfaceVariant,
                ),
                title: const Text('一键诊断服务器连通性'),
                subtitle: Text(
                  settings.hasCloudServerConfig
                      ? '探测网关、认证与托管 AI 代理延迟（不消耗额度）'
                      : '请先填写上方云端服务地址后再探测连通性',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  if (!settings.hasCloudServerConfig) {
                    AppToast.show(
                      context,
                      '尚未配置云端服务地址，请先填写 Supabase URL 与 Anon Key',
                      isError: true,
                    );
                    _editServerConfig(context, settings);
                    return;
                  }
                  ServerHealthDialog.show(
                    context,
                    supabaseUrl: settings.supabaseUrl,
                    supabaseAnonKey: settings.supabaseAnonKey,
                  );
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),

        const SectionTitle(title: '统一 AI 引擎（识图 & 提纲出题）'),
        Card(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    return SizedBox(
                      width: constraints.maxWidth,
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 12,
                        runSpacing: 8,
                        children: [
                          Text(
                            '路由模式',
                            style: AppTypography.uiStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerRight,
                            child: SegmentedButton<AiRouteMode>(
                              showSelectedIcon: false,
                              segments: const [
                                ButtonSegment(
                                  value: AiRouteMode.serverManaged,
                                  label: Text('官方托管'),
                                ),
                                ButtonSegment(
                                  value: AiRouteMode.customApiKey,
                                  label: Text('自备 Key'),
                                ),
                              ],
                              selected: {settings.aiRouteMode},
                              onSelectionChanged: (v) =>
                                  settings.setAiRouteMode(v.first),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
              if (isServerMode) ...[
                const Divider(height: 1),
                ValueListenableBuilder<AiQuotaInfo?>(
                  valueListenable: AiQuotaStore.instance.quota,
                  builder: (context, quota, _) {
                    final subtitle = quota == null
                        ? '登录后发送任意 AI 请求将同步当日剩余免费次数'
                        : '今日剩余 ${quota.remainingQuota} / ${quota.dailyQuota} 次（每日 UTC 0 点 / 北京时间 08:00 重置）';
                    return ListTile(
                      leading: Icon(
                        Icons.bolt_outlined,
                        color: cs.primary,
                      ),
                      title: const Text('官方托管每日配额'),
                      subtitle: Text(subtitle),
                    );
                  },
                ),
              ],
              const Divider(height: 1),
              ListTile(
                leading: Icon(Icons.help_outline, color: cs.primary),
                title: Text('查看模式说明', style: TextStyle(color: cs.primary)),
                onTap: () => _showApiTutorial(context),
              ),
              if (!isServerMode) ...[
                const Divider(height: 1),
                ListTile(
                  title: const Text('API Base URL'),
                  subtitle: Text(
                    settings.ocrApiUrl.isEmpty ? '未设置' : settings.ocrApiUrl,
                  ),
                  trailing: const Icon(Icons.edit, size: 18),
                  onTap: () => _editTextField(
                    context,
                    'API Base URL',
                    settings.ocrApiUrl,
                    settings.setOcrApiUrl,
                    hint: 'https://api.deepseek.com/chat/completions',
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  title: const Text('API Key'),
                  subtitle: Text(
                    settings.ocrApiKey.isEmpty ? '未设置' : '••••••••',
                  ),
                  trailing: const Icon(Icons.edit, size: 18),
                  onTap: () => _editTextField(
                    context,
                    'API Key',
                    settings.ocrApiKey,
                    settings.setOcrApiKey,
                    isPassword: true,
                    hint: 'sk-...',
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  title: const Text('Model Name'),
                  subtitle: Text(
                    settings.ocrModelName.isEmpty
                        ? '未设置'
                        : settings.ocrModelName,
                  ),
                  trailing: const Icon(Icons.edit, size: 18),
                  onTap: () => _editTextField(
                    context,
                    'Model Name',
                    settings.ocrModelName,
                    settings.setOcrModelName,
                    hint: 'deepseek-chat',
                  ),
                ),
              ],
              const Divider(height: 1),
              SwitchListTile(
                secondary: const Icon(Icons.shield_outlined),
                title: const Text('AI 请求附带课表与错题上下文'),
                subtitle: Text(
                  settings.aiShareWorkspaceContext
                      ? '将当前学期课程、排课槽位、待办与错题摘要发送至 ${settings.describeAiRecipient()} 以提升消歧精度'
                      : '已开启隐私精简：仅发送用户显式输入的文本与附件',
                  style: const TextStyle(fontSize: 12),
                ),
                value: settings.aiShareWorkspaceContext,
                onChanged: settings.setAiShareWorkspaceContext,
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.privacy_tip_outlined),
                title: const Text('AI 数据外发授权状态'),
                subtitle: Text(
                  settings.hasAiDataConsentFor(settings.aiRouteMode)
                      ? '当前模式已授权外发（可随时重置，下次调用将重新确认）'
                      : '当前模式尚未授权（首次调用前会弹窗告知接收方与数据范围）',
                  style: const TextStyle(fontSize: 12),
                ),
                trailing: TextButton(
                  onPressed: (settings.aiConsentServerManaged ||
                          settings.aiConsentCustomApiKey)
                      ? () async {
                          await settings.resetAiDataConsents();
                          if (context.mounted) {
                            AppToast.show(context, '已重置 AI 数据外发授权');
                          }
                        }
                      : null,
                  child: const Text('重置'),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: _testingAi
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.network_check_outlined),
                title: Text(_testingAi ? '正在测试连通性…' : '测试 AI 连通性'),
                onTap: _testingAi ? null : _testAiConnection,
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
      ],
    );
  }
}

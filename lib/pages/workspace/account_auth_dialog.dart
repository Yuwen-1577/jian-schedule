import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/cloud_sync_provider.dart';
import '../../providers/schedule_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../services/ai_gateway_service.dart';
import '../../services/supabase_cloud_service.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../utils/provider_extensions.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/motion_widgets.dart';

/// 账号登录 / 注册弹窗（桌面居中 Dialog / 手机底部弹窗）。
/// 遵循 Local-First 承诺：未登录完全离线可用；首次登录后自动认领本机离线数据并双向增量同步。
class AccountAuthDialog extends StatefulWidget {
  const AccountAuthDialog({super.key, this.onOpenServerSettings});

  final VoidCallback? onOpenServerSettings;

  static Future<bool?> show(
    BuildContext context, {
    VoidCallback? onOpenServerSettings,
  }) {
    // UI-07：按宽高双维度判断桌面布局，避免横屏手机误弹大 Dialog 导致底部裁剪
    final wide = isDesktopSize(MediaQuery.sizeOf(context));
    final child = AccountAuthDialog(
      onOpenServerSettings: onOpenServerSettings,
    );
    if (wide) {
      return showExpressiveDialog<bool>(
        context: context,
        builder: (_) => Dialog(
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: SingleChildScrollView(child: child),
          ),
        ),
      );
    }
    return showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (_) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SingleChildScrollView(child: child),
      ),
    );
  }

  @override
  State<AccountAuthDialog> createState() => _AccountAuthDialogState();
}

class _AccountAuthDialogState extends State<AccountAuthDialog> {
  final TextEditingController _emailCtrl = TextEditingController();
  final TextEditingController _passwordCtrl = TextEditingController();
  final TextEditingController _confirmCtrl = TextEditingController();

  bool _isSignUp = false;
  bool _obscurePassword = true;
  bool _submitting = false;
  bool _sendingReset = false;
  String? _error;
  String? _infoMessage;

  @override
  void dispose() {
    _emailCtrl.dispose();
    _passwordCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    // UI-08：防止回车键或双击触发并发重复提交
    if (_submitting || _sendingReset) return;
    final cloud = context.tryRead<CloudSyncProvider>();
    if (cloud == null) {
      setState(() => _error = '当前环境未挂载云同步服务');
      return;
    }

    if (!cloud.isServerConfigured) {
      setState(() {
        _infoMessage = null;
        _error = '尚未配置云端服务地址，请先点击上方「去配置服务地址」填写 Supabase 信息';
      });
      return;
    }

    final email = _emailCtrl.text.trim();
    final password = _passwordCtrl.text;

    if (email.isEmpty || !email.contains('@')) {
      setState(() => _error = '请输入有效的邮箱地址');
      return;
    }
    if (password.length < 6) {
      setState(() => _error = '密码至少需要 6 位字符');
      return;
    }
    if (_isSignUp && password != _confirmCtrl.text) {
      setState(() => _error = '两次输入的密码不一致');
      return;
    }

    final schedule = context.read<ScheduleProvider>();
    final workspace = context.read<WorkspaceProvider>();
    final rootOverlay = Overlay.maybeOf(context, rootOverlay: true);

    setState(() {
      _submitting = true;
      _error = null;
      _infoMessage = null;
    });

    try {
      void reloadMergedData() {
        schedule.loadData();
        workspace.refresh();
      }

      final summary = _isSignUp
          ? await cloud.signUp(
              email: email,
              password: password,
              onDataMerged: reloadMergedData,
            )
          : await cloud.signIn(
              email: email,
              password: password,
              onDataMerged: reloadMergedData,
            );

      if (!mounted) return;
      final toastText =
          '${_isSignUp ? '注册' : '登录'}成功 · 已同步（上传 ${summary.pushedCount} 条，拉取 ${summary.pulledCount} 条）';
      // UI-15：使用 pop 前捕获的 rootOverlay 展示 Toast，避免在已退栈 context 上查找 Overlay
      Navigator.of(context).pop(true);
      if (rootOverlay != null && rootOverlay.mounted) {
        AppToast.show(context, toastText, overlay: rootOverlay);
      }
    } on CloudServerException catch (e) {
      if (!mounted) return;
      final msg = e.message.trim();
      // INFRA-02 / MAILER_AUTOCONFIRM=false：注册成功等待邮箱确认时展示友好引导并切回登录页
      if (_isSignUp &&
          (msg.contains('确认链接') || msg.contains('前往邮箱') || msg.contains('验证邮件'))) {
        setState(() {
          _submitting = false;
          _isSignUp = false;
          _error = null;
          _infoMessage = msg;
        });
        return;
      }
      setState(() {
        _submitting = false;
        _error = msg.isNotEmpty
            ? msg
            : UnifiedAiGateway.sanitizeUserErrorMessage(
                e,
                fallback: '操作失败，请检查账号或网络后重试',
              );
      });
    } catch (e) {
      if (!mounted) return;
      // UI-14：过滤原始 Dart 异常堆栈，仅展示友好错误提示
      setState(() {
        _submitting = false;
        _error = UnifiedAiGateway.sanitizeUserErrorMessage(
          e,
          fallback: '操作失败，请检查网络或账号后重试',
        );
      });
    }
  }

  Future<void> _sendPasswordReset() async {
    if (_submitting || _sendingReset) return;
    final cloud = context.tryRead<CloudSyncProvider>();
    if (cloud == null) {
      setState(() => _error = '当前环境未挂载云同步服务');
      return;
    }
    if (!cloud.isServerConfigured) {
      setState(() {
        _infoMessage = null;
        _error = '尚未配置云端服务地址，请先配置后再使用找回密码';
      });
      return;
    }

    final email = _emailCtrl.text.trim();
    if (email.isEmpty || !email.contains('@')) {
      setState(() {
        _infoMessage = null;
        _error = '请先在上方填写你要找回密码的注册邮箱';
      });
      return;
    }

    setState(() {
      _sendingReset = true;
      _error = null;
      _infoMessage = null;
    });

    try {
      await cloud.sendPasswordResetEmail(email);
      if (!mounted) return;
      setState(() {
        _sendingReset = false;
        _infoMessage = '已向 $email 发送密码重置邮件，请查收收件箱（及垃圾箱）完成重置。';
      });
    } on CloudServerException catch (e) {
      if (!mounted) return;
      setState(() {
        _sendingReset = false;
        _error = e.message.trim().isNotEmpty
            ? e.message.trim()
            : '发送密码重置邮件失败，请稍后重试';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sendingReset = false;
        _error = UnifiedAiGateway.sanitizeUserErrorMessage(
          e,
          fallback: '发送密码重置邮件失败，请检查网络后重试',
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final cloud = context.tryWatch<CloudSyncProvider>();
    final configured = cloud?.isServerConfigured ?? false;

    return Container(
      color: ws.cardBg,
      padding: const EdgeInsets.fromLTRB(22, 18, 22, 22),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Icon(
                  Icons.cloud_sync_outlined,
                  size: 16,
                  color: cs.primary,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _isSignUp ? '注册简课表云端账号' : '登录简课表云同步',
                      style: const TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      'Android 与 Windows 双向增量同步 · 官方 AI 配额',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '关闭',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 18),
                onPressed: () => Navigator.of(context).pop(false),
              ),
            ],
          ),
          const SizedBox(height: 16),

          // 登录 / 注册切换
          SegmentedButton<bool>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: false, label: Text('登录账号')),
              ButtonSegment(value: true, label: Text('注册新账号')),
            ],
            selected: {_isSignUp},
            onSelectionChanged: _submitting
                ? null
                : (v) => setState(() {
                    _isSignUp = v.first;
                    _error = null;
                    _infoMessage = null;
                  }),
          ),
          const SizedBox(height: 14),

          // 服务地址提醒或 Local-First 安心说明
          if (!configured)
            Container(
              padding: const EdgeInsets.all(11),
              decoration: BoxDecoration(
                color: ws.urgentBg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: ws.urgent.withValues(alpha: 0.35),
                  width: 0.75,
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.info_outline, size: 16, color: ws.urgent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '尚未配置云端服务地址',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: ws.urgent,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          isDesktopSize(MediaQuery.sizeOf(context))
                              ? '未配置云端地址时仍可完全离线使用；如需同步，请在「设置 → AI 与云同步」填写你的 Supabase URL 与 Anon Key。'
                              : '未配置云端地址时仍可完全离线使用；如需同步，请在「设置 → 账号与云同步」填写你的 Supabase URL 与 Anon Key。',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                            height: 1.4,
                          ),
                        ),
                        if (widget.onOpenServerSettings != null) ...[
                          const SizedBox(height: 6),
                          TextButton(
                            style: TextButton.styleFrom(
                              padding: EdgeInsets.zero,
                              minimumSize: const Size(0, 26),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            onPressed: () {
                              Navigator.of(context).pop(false);
                              widget.onOpenServerSettings!.call();
                            },
                            child: const Text('去配置服务地址 →'),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            )
          else
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
              decoration: BoxDecoration(
                color: ws.sidebarBg.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: ws.subtleBorder, width: 0.75),
              ),
              child: Text(
                '本地优先保护：登录后会自动合并本机所有离线课表、DDL、速记与题库到云端，退出登录不删除本机数据。',
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
            ),

          const SizedBox(height: 14),
          TextField(
            controller: _emailCtrl,
            keyboardType: TextInputType.emailAddress,
            textInputAction: TextInputAction.next,
            decoration: const InputDecoration(
              labelText: '邮箱',
              hintText: 'student@university.edu.cn',
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _passwordCtrl,
            obscureText: _obscurePassword,
            textInputAction: _isSignUp
                ? TextInputAction.next
                : TextInputAction.done,
            onSubmitted: _isSignUp ? null : (_) => _submit(),
            decoration: InputDecoration(
              labelText: '密码',
              hintText: '至少 6 位字符',
              isDense: true,
              suffixIcon: IconButton(
                tooltip: _obscurePassword ? '显示密码' : '隐藏密码',
                icon: Icon(
                  _obscurePassword
                      ? Icons.visibility_outlined
                      : Icons.visibility_off_outlined,
                  size: 18,
                ),
                onPressed: () =>
                    setState(() => _obscurePassword = !_obscurePassword),
              ),
            ),
          ),
          if (!_isSignUp) ...[
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  minimumSize: const Size(0, 26),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: (_submitting || _sendingReset)
                    ? null
                    : _sendPasswordReset,
                child: Text(
                  _sendingReset ? '发送重置邮件中…' : '忘记密码？',
                  style: TextStyle(
                    fontSize: 12,
                    color: configured ? null : cs.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ],
          if (_isSignUp) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _confirmCtrl,
              obscureText: _obscurePassword,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
              decoration: const InputDecoration(
                labelText: '确认密码',
                hintText: '再次输入密码',
                isDense: true,
              ),
            ),
          ],

          if (_infoMessage != null) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: ws.doneBg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: ws.done.withValues(alpha: 0.3),
                  width: 0.75,
                ),
              ),
              child: Text(
                _infoMessage!,
                style: TextStyle(fontSize: 12, color: ws.done, height: 1.4),
              ),
            ),
          ],

          if (_error != null) ...[
            const SizedBox(height: 10),
            Text(
              _error!,
              style: TextStyle(fontSize: 12, color: ws.urgent, height: 1.4),
            ),
          ],

          const SizedBox(height: 18),
          FilledButton(
            onPressed: _submitting ? null : _submit,
            child: _submitting
                ? SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: cs.onPrimary,
                    ),
                  )
                : Text(_isSignUp ? '注册并同步本机数据' : '登录并开始同步'),
          ),
        ],
      ),
    );
  }
}

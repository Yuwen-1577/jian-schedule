import 'package:flutter/material.dart';

import '../services/server_health_service.dart';
import '../theme/app_theme.dart';

/// 一键服务器连通性与往返延迟（RTT）零额度诊断弹窗（支持桌面与移动端）。
class ServerHealthDialog extends StatefulWidget {
  const ServerHealthDialog({
    super.key,
    required this.supabaseUrl,
    this.supabaseAnonKey = '',
    this.service,
  });

  final String supabaseUrl;
  final String supabaseAnonKey;
  final ServerHealthService? service;

  static Future<void> show(
    BuildContext context, {
    required String supabaseUrl,
    String supabaseAnonKey = '',
    ServerHealthService? service,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => ServerHealthDialog(
        supabaseUrl: supabaseUrl,
        supabaseAnonKey: supabaseAnonKey,
        service: service,
      ),
    );
  }

  @override
  State<ServerHealthDialog> createState() => _ServerHealthDialogState();
}

class _ServerHealthDialogState extends State<ServerHealthDialog> {
  bool _loading = true;
  ServerHealthReport? _report;
  String? _error;

  @override
  void initState() {
    super.initState();
    _runProbe();
  }

  Future<void> _runProbe() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final service = widget.service ?? ServerHealthService();
      final report = await service.probe(
        supabaseUrl: widget.supabaseUrl,
        supabaseAnonKey: widget.supabaseAnonKey,
      );
      if (!mounted) return;
      setState(() {
        _report = report;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final report = _report;

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500, maxHeight: 620),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.monitor_heart_outlined,
                    size: 20,
                    color: cs.primary,
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      '服务器连通性诊断（不消耗额度）',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                widget.supabaseUrl.trim().isEmpty
                    ? '未配置服务器地址'
                    : widget.supabaseUrl.trim(),
                style: TextStyle(
                  fontSize: 12,
                  color: cs.onSurfaceVariant,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 14),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 28),
                  child: Column(
                    children: [
                      SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2.4),
                      ),
                      SizedBox(height: 12),
                      Text(
                        '正在检测服务器网关、账号认证服务与托管 AI…',
                        style: TextStyle(fontSize: 12.5),
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ),
                )
              else if (_error != null)
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: ws.urgentBg,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.error_outline, size: 18, color: ws.urgent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _error!,
                          style: TextStyle(fontSize: 12.5, color: ws.urgent),
                        ),
                      ),
                    ],
                  ),
                )
              else if (report != null) ...[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  decoration: BoxDecoration(
                    color: report.allHealthy ? ws.doneBg : ws.examBg,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        report.allHealthy
                            ? Icons.check_circle_outline_rounded
                            : Icons.info_outline_rounded,
                        size: 18,
                        color: report.allHealthy ? ws.done : ws.exam,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          report.allHealthy
                              ? '全部 ${report.checks.length} 项服务正常 · 平均延迟 ${report.averageLatencyMs} ms'
                              : '通过 ${report.healthyCount}/${report.checks.length} 项 · 请查看异常项建议',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: report.allHealthy ? ws.done : ws.exam,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                for (final item in report.checks) ...[
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(11),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: item.ok
                            ? cs.outlineVariant
                            : ws.urgent.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              item.ok
                                  ? Icons.check_circle_rounded
                                  : Icons.cancel_rounded,
                              size: 16,
                              color: item.ok ? ws.done : ws.urgent,
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                '${_friendlyLabel(item.label)} (${item.path})',
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            Text(
                              '${item.latencyMs} ms',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: cs.onSurfaceVariant,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                          ],
                        ),
                        if (item.detail.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            item.detail,
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                        if (!item.ok && item.hint != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            _friendlyHint(item.hint!),
                            style: TextStyle(
                              fontSize: 11.5,
                              color: ws.exam,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: _loading ? null : _runProbe,
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('重新检测'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('完成'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _friendlyLabel(String raw) {
    return raw.replaceAll('账号认证 (Auth)', '账号认证服务');
  }

  static String _friendlyHint(String raw) {
    return raw
        .replaceAll('GoTrue 容器', '账号认证服务')
        .replaceAll('GoTrue', '账号认证服务')
        .replaceAll('deploy/docker-compose.yml 中 ai-proxy 容器', '服务端托管 AI 代理服务');
  }
}

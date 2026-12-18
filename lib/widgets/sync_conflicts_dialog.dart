import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/workspace_provider.dart';
import '../services/server_contracts.dart';
import '../theme/app_theme.dart';
import 'app_toast.dart';

/// 云同步冲突可视化与人工恢复面板（支持宽屏桌面与窄屏自适应，绝不溢出）。
class SyncConflictsDialog extends StatefulWidget {
  const SyncConflictsDialog({super.key});

  static Future<void> show(BuildContext context) {
    return showDialog<void>(
      context: context,
      builder: (_) => const SyncConflictsDialog(),
    );
  }

  @override
  State<SyncConflictsDialog> createState() => _SyncConflictsDialogState();
}

class _SyncConflictsDialogState extends State<SyncConflictsDialog> {
  final Set<String> _restoringKeys = <String>{};

  void _reloadWorkspaceData(BuildContext context) {
    try {
      context.read<ScheduleProvider>().loadData();
    } on ProviderNotFoundException {
      // 独立测试上下文可能未注入 ScheduleProvider
    }
    try {
      context.read<WorkspaceProvider>().refresh();
    } on ProviderNotFoundException {
      // 独立测试上下文可能未注入 WorkspaceProvider
    }
  }

  String _formatServerTime(String? rawIso) {
    if (rawIso == null || rawIso.trim().isEmpty) return '未知时间';
    final parsed = DateTime.tryParse(rawIso)?.toLocal();
    if (parsed == null) return rawIso;
    return DateFormat('M/d HH:mm:ss').format(parsed);
  }

  Future<void> _restoreLocal(
    CloudSyncProvider cloud,
    SyncConflictRecord record,
  ) async {
    if (_restoringKeys.contains(record.key)) return;
    setState(() => _restoringKeys.add(record.key));
    try {
      final summary = await cloud.keepLocalConflictAndResync(
        record,
        onDataMerged: () {
          if (mounted) _reloadWorkspaceData(context);
        },
      );
      if (!mounted) return;
      if (summary != null) {
        AppToast.show(
          context,
          summary.conflictCount > 0
              ? '已写回「${record.displayTitle}」，但云端同时存在更新，请再次核对'
              : '已用本机版本重推「${record.displayTitle}」',
        );
      } else {
        AppToast.show(context, '已恢复「${record.displayTitle}」的本机版本');
      }
    } catch (e) {
      if (mounted) {
        AppToast.show(context, '恢复本机版本失败：$e', isError: true);
      }
    } finally {
      if (mounted) {
        setState(() => _restoringKeys.remove(record.key));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final cloud = context.watch<CloudSyncProvider>();
    final conflicts = cloud.recentConflicts;
    final isSyncing = cloud.status == CloudSyncStatus.syncing;

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 620),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.compare_arrows_rounded,
                    size: 20,
                    color: conflicts.isEmpty ? ws.done : ws.exam,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      conflicts.isEmpty
                          ? '云同步冲突已全部处理'
                          : '发现 ${conflicts.length} 条同步冲突',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                conflicts.isEmpty
                    ? '本机与云端数据当前无待处理冲突。'
                    : '多端并发修改同一条记录时，系统已先收敛为较新的云端版本。你可保留云端版本，或将冲突前的本机版本写回并重推覆盖云端。',
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.45,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              if (conflicts.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 28),
                  child: Column(
                    children: [
                      Icon(
                        Icons.verified_outlined,
                        size: 36,
                        color: ws.done,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '所有同步冲突已解决',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface,
                        ),
                      ),
                    ],
                  ),
                )
              else
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: conflicts.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      final record = conflicts[index];
                      final restoring = _restoringKeys.contains(record.key);
                      return Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: ws.exam.withValues(alpha: 0.35),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: ws.exam.withValues(alpha: 0.14),
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                  child: Text(
                                    record.tableLabel,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: ws.exam,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    record.displayTitle,
                                    style: const TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ),
                            if (record.localSummary.isNotEmpty) ...[
                              const SizedBox(height: 6),
                              Text(
                                '本机快照：${record.localSummary}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.onSurfaceVariant,
                                ),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                            if (record.cloudSummary.isNotEmpty) ...[
                              const SizedBox(height: 3),
                              Text(
                                '云端版本：${record.cloudSummary}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.primary,
                                  fontWeight: FontWeight.w500,
                                ),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                            const SizedBox(height: 4),
                            Text(
                              '云端更新时间：${_formatServerTime(record.serverUpdatedAt)}',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: cs.onSurfaceVariant,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                            const SizedBox(height: 10),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              alignment: WrapAlignment.end,
                              children: [
                                OutlinedButton(
                                  onPressed: restoring
                                      ? null
                                      : () => cloud.dismissConflict(record),
                                  child: const Text('保留云端'),
                                ),
                                FilledButton.tonalIcon(
                                  onPressed: restoring || isSyncing
                                      ? null
                                      : () => _restoreLocal(cloud, record),
                                  icon: restoring
                                      ? const SizedBox(
                                          width: 13,
                                          height: 13,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : const Icon(
                                          Icons.restore_rounded,
                                          size: 15,
                                        ),
                                  label: Text(
                                    restoring ? '正在重推…' : '改用本机版本重推',
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              const SizedBox(height: 14),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (conflicts.isNotEmpty)
                    TextButton(
                      onPressed: _restoringKeys.isNotEmpty
                          ? null
                          : () {
                              cloud.acknowledgeConflicts();
                              AppToast.show(context, '已确认保留全部云端版本');
                            },
                      child: const Text('全部保留云端版本'),
                    ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
